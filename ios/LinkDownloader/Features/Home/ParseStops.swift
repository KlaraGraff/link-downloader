import CoreKit
import Foundation

/// Why cards wait. Compared by identity: each stop is one event.
@MainActor
final class ParseStop {
    let head: String
    let site: String
    /// The site asks for a human check at `page`; otherwise it says too many requests.
    let isGate: Bool
    let url: String
    let page: String

    init(why: String, site: String, isGate: Bool, url: String = "", page: String = "") {
        // "Try again later" is said by the words that follow.
        head = why.replacingOccurrences(of: "，(过一会儿|请稍后)再试$", with: "", options: .regularExpression)
        self.site = site
        self.isGate = isGate
        self.url = url
        self.page = page
    }

    func said(_ count: Int) -> String {
        isGate ? "\(head)，剩下的 \(count) 个先停着" : "\(head)：剩下的 \(count) 个先停着，过几分钟再点「继续解析」"
    }
}

/// When a site asks for a human check (or says too many requests twice in a row), the links behind it would fail too:
/// they wait instead (`ParseStops.kt`).
@MainActor
final class ParseStops {
    private final class Halt {
        let why: ParseStop
        let upTo: Int
        var isTold = false

        init(why: ParseStop, upTo: Int) {
            self.why = why
            self.upTo = upTo
        }
    }

    private let cards: () -> [HomeResultCard]
    /// Counts up with each added card, request and "go on": only the order matters, not the clock.
    private var count = 0
    private var halts: [String: Halt] = [:]
    /// Site: when the requests were sent that were refused as too many, in a row.
    private var busy: [String: [Int]] = [:]
    /// Site: when the user passed the check or asked to go on.
    private var passed: [String: Int] = [:]

    init(cards: @escaping () -> [HomeResultCard]) {
        self.cards = cards
    }

    private func next() -> Int {
        count += 1
        return count
    }

    func start(_ card: HomeResultCard) {
        card.asked = next()
        card.stop = nil
    }

    func sent(_ card: HomeResultCard) {
        card.sent = next()
        card.hasBegun = true
    }

    /// Sites that are being parsed, apart from `list`.
    func going(except list: [HomeResultCard]) -> Set<String> {
        let ids = Set(list.map(\.id))
        return Set(cards().filter { $0.isParsing && !ids.contains($0.id) }.map(\.site))
    }

    private func calm(_ site: String, before: Int) {
        busy[site]?.removeAll { $0 < before }
    }

    /// `list` starts. Where nothing else of its site runs, an old refusal does not count against this batch.
    func begin(_ list: [HomeResultCard], going: Set<String>, at: Int = .max) {
        for card in list where !going.contains(card.site) { calm(card.site, before: at) }
    }

    func ok(_ card: HomeResultCard) { busy[card.site] = nil }

    func moved() { busy.removeAll() }

    func verified(_ site: String) {
        passed[site] = next()
        busy[site] = nil
    }

    /// The user wants these to go on. Call it once more with the returned time when their sites are known.
    @discardableResult
    func again(_ list: [HomeResultCard], at known: Int? = nil) -> Int {
        let at = known ?? next()
        for site in Set(list.map(\.site)) where (passed[site] ?? 0) < at {
            passed[site] = at
            calm(site, before: at)
        }
        return at
    }

    /// The answer belongs to a request from before the user passed the check: ask again.
    func isEarly(_ card: HomeResultCard, level: Int) -> Bool {
        level > 0 && card.sent <= (passed[card.site] ?? 0)
    }

    /// The site stopped again meanwhile: wait with the others. False = not stopped.
    func join(_ card: HomeResultCard) -> Bool {
        guard let halt = current(card.site) else { return false }
        card.hold(halt.why)
        return true
    }

    private func current(_ site: String) -> Halt? {
        guard let halt = halts[site], halt.upTo >= (passed[site] ?? 0),
              !halt.isTold || cards().contains(where: { $0.stop === halt.why }) else { return nil }
        return halt
    }

    /// How many cards stopped, or nil when `card` itself waits too instead of showing the same error again.
    func failed(_ card: HomeResultCard, level: Int, why: ParseStop, atHand: Set<String> = []) -> Int? {
        let site = card.site
        if level == 1 { busy[site, default: []].append(card.sent) }
        guard !site.isEmpty, level > 0, level == 2 || busy[site, default: []].count >= 2 else { return 0 }
        let halt: Halt
        var isLate = false
        if let old = current(site), card.asked <= old.upTo, old.why.isGate || level == 1 {
            halt = old
            isLate = true
        } else {
            halt = Halt(why: why, upTo: count)
            halts[site] = halt
        }
        let known = atHand.contains(card.sourceURL) ? [] : atHand // if it failed itself, the others at hand will too
        var stopped = 0
        for other in cards() where other.site == site && other.asked <= halt.upTo && !known.contains(other.sourceURL) {
            if other.pause(halt.why) { stopped += 1 }
        }
        // Cards that stopped earlier for too many requests go on together after the check.
        for other in cards() {
            if let stop = other.stop, stop.site == site, halt.why.isGate || !stop.isGate { other.stop = halt.why }
        }
        if isLate && stopped > 0 { halt.isTold = false }
        guard isLate, level == 2 else { return stopped }
        card.hold(halt.why)
        return nil
    }

    /// What to say about a stopped site, once per stop.
    func news(_ site: String) -> String? {
        guard let halt = halts[site], !halt.isTold else { return nil }
        let waiting = cards().filter { $0.stop === halt.why }.count
        guard waiting > 0 else { return nil }
        halt.isTold = true
        return halt.why.said(waiting)
    }
}

/// Which network is used. Coming back to the same one after a break counts as a change too.
struct NetworkRoute {
    private var last: String?
    private var isOffline = false

    /// `now` is nil while there is no network.
    mutating func moved(to now: String?) -> Bool {
        guard let now else {
            isOffline = true
            return false
        }
        defer { (last, isOffline) = (now, false) }
        return last != nil && (isOffline || last != now)
    }
}

extension HomeResultCard {
    var isParsing: Bool {
        if case .parsing = state { return true }
        return false
    }

    var errorInfo: ParseErrorInfo? {
        if case .error(let info) = state { return info }
        return nil
    }

    /// A site stops only waiting cards; the user (nil) also stops running ones.
    func pause(_ why: ParseStop?) -> Bool {
        guard isParsing, !(hasBegun && why != nil) else { return false }
        hold(why)
        return true
    }

    func hold(_ why: ParseStop?) {
        endRun?()
        endRun = nil
        state = .paused
        stop = why
    }

    func waits(for site: String) -> Bool { stop?.isGate == true && stop?.site == site }

    func asksForCheck(of site: String) -> Bool { errorInfo?.action == .verify && errorInfo?.site == site }
}

extension [HomeResultCard] {
    /// Why cards wait, a human check first. Nil when only the user paused.
    @MainActor var stopped: ParseStop? {
        let stops = compactMap(\.stop)
        return stops.first(where: \.isGate) ?? stops.first
    }

    /// A retry of the card that asks for the check also continues the ones that wait for it.
    @MainActor func withStopped(from all: [HomeResultCard]) -> [HomeResultCard] {
        let gates = Set(filter { $0.errorInfo?.action == .verify }.compactMap { $0.errorInfo?.site })
        let mine = Set(map(\.id))
        return self + all.filter { card in !mine.contains(card.id) && gates.contains(where: card.waits(for:)) }
    }

    /// What "continue" takes. With `busy`, only what this site stopped for too many requests.
    @MainActor func toContinue(busy: String? = nil) -> [HomeResultCard] {
        if let busy { return filter { $0.stop?.isGate == false && $0.stop?.site == busy } }
        let gates = Set(compactMap { $0.stop?.isGate == true ? $0.stop?.site : nil })
        return filter { card in card.state == .paused || gates.contains(where: card.asksForCheck(of:)) }
    }
}
