import CoreGraphics
import CoreKit
import Foundation
import Observation
import PanKit
import SwiftUI

/// Card presentation state on the Home screen (PLAN.md §7 / §15.7).
enum HomeCardState: Equatable, Sendable {
    case parsing(waitingInQueue: Bool, note: String)
    case video(ParsedMedia, selectedOptionIndex: Int, pickedImages: Set<Int>?)
    case playlist(PlaylistSheet)
    case error(ParseErrorInfo)
    case paused
}

/// One parsed link card displayed in `HomeView`.
@Observable
@MainActor
final class HomeResultCard: Identifiable {
    let id: String
    let sourceURL: String
    let batchNumber: Int
    let orderInBatch: Int
    var state: HomeCardState
    var lastClipRange: TimeRangeSeconds?
    var enqueuedCount: Int = 0
    var enqueuedTaskIDs: Set<String> = []
    /// Files saved by this card's tasks, kept after the task list is cleared.
    var savedFiles: [String: Date] = [:]
    /// The user confirmed that an uncertain save is in Photos; it has no address to check.
    var isSaveConfirmed = false
    /// Set while a download is being added, so another tap can't add it twice.
    var isEnqueuing = false
    var isSavingCover: Bool = false
    /// False for a link from a list: its own collection is not looked up.
    var probesCollection = true
    /// Download by this resolution as soon as it is parsed (0 = highest).
    var autoResolution: Int?
    /// Why it waits; nil when the user paused it.
    var stop: ParseStop?
    /// Set once its request is sent.
    var hasBegun = false
    @ObservationIgnored var site = ""
    @ObservationIgnored var asked = 0
    @ObservationIgnored var sent = 0
    /// Ends the current run: its late answer no longer counts.
    @ObservationIgnored var endRun: (() -> Void)?

    init(
        id: String = UUID().uuidString,
        sourceURL: String,
        batchNumber: Int,
        orderInBatch: Int = 0,
        state: HomeCardState
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.batchNumber = batchNumber
        self.orderInBatch = orderInBatch
        self.state = state
    }

    /// Known without looking for the file, which may have been deleted since.
    var wasDownloaded: Bool {
        !savedFiles.isEmpty || parsedMedia?.historyHits.contains { !$0.uri.isEmpty } == true
    }

    var parsedMedia: ParsedMedia? {
        if case .video(let media, _, _) = state { return media }
        return nil
    }

    var selectedOptionIndex: Int {
        if case .video(_, let idx, _) = state { return idx }
        return 0
    }

    var pickedImages: Set<Int>? {
        if case .video(_, _, let picked) = state { return picked }
        return nil
    }

    var selectedOption: MediaOption? {
        guard let media = parsedMedia, media.options.indices.contains(selectedOptionIndex) else {
            return parsedMedia?.options.first
        }
        return media.options[selectedOptionIndex]
    }
}

struct SavedNotice: Equatable, Sendable {
    /// As long as a toast stays on screen.
    static let lifetime: TimeInterval = 2.4

    let text: String
    let count: Int
    let date: Date
}

/// What a tap on a result card's cover finds.
enum DownloadedMediaLookup: Equatable, Sendable {
    case found(ResolvedMediaAsset)
    /// Nothing to open yet; `started` when a task for it is still queued, running, paused or failed.
    case notReady(started: Bool)
    /// It was downloaded, but the file is gone.
    case missing
}

/// Classification of incoming text routed to video, pan, Telegram, or mixed flows.
enum IntakeRouteResult: Equatable, Sendable {
    case videoURLs([String])
    case panLinks([PanLink])
    case telegramLinks([TelegramLink])
    case mixed(videoURLs: [String], panLinks: [PanLink], telegramLinks: [TelegramLink])
    case none(reason: String?)
}

/// Primary call-to-action derived from `ParseErrorInfo` for error cards.
enum ErrorCardPrimaryAction: Equatable, Sendable {
    case none
    case openLogin(label: String, isProminent: Bool)
    case importCookies(label: String)
    case humanCheck
}

/// Pure, unit-testable mapping from `ParseErrorInfo` to error card buttons (WO-05).
struct ErrorCardActionPlan: Equatable, Sendable {
    let primaryAction: ErrorCardPrimaryAction
    let showsRetry: Bool
    let showsHelp: Bool
    let showsCheckCoreUpdate: Bool

    init(error: ParseErrorInfo, allowsOnlineCoreUpdate: Bool = true) {
        self.showsRetry = !error.isDead
        self.showsHelp = !error.helpTopic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.showsCheckCoreUpdate = allowsOnlineCoreUpdate && error.isOutdated

        switch error.action {
        case .importCookies:
            self.primaryAction = .importCookies(label: "导入登录信息")
        case .login:
            let label = error.site == "bilibili.com" ? "登录 B站" : "去登录"
            self.primaryAction = .openLogin(label: label, isProminent: true)
        case .loginAgain:
            let label = error.site == "bilibili.com" ? "重新登录 B站" : "重新登录"
            self.primaryAction = .openLogin(label: label, isProminent: true)
        case .maybeLogin:
            let label = error.site == "bilibili.com" ? "登录 B站" : "登录这个网站"
            self.primaryAction = .openLogin(label: label, isProminent: false)
        case .verify:
            self.primaryAction = HumanCheck.isOffered(site: error.site) ? .humanCheck : .none
        case .sniff, .none:
            self.primaryAction = .none
        }
    }
}

/// Pure validation helper for `ClipRangeSheet`.
enum ClipRangeValidator {
    static func validate(start: Double, end: Double, totalDuration: Double?) -> String? {
        if start < 0 {
            return "开始时间不能小于 00:00"
        }
        if end - start < 1.0 {
            return "结束时间要比开始时间晚至少 1 秒"
        }
        if let total = totalDuration, total > 0, end > total + 1.0 {
            return "结束时间超过了视频总长 \(HomeFormatting.duration(total))"
        }
        return nil
    }
}

/// Shared pure formatting & option selection helpers (zero main-thread heavy work).
enum HomeFormatting {
    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func clock(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func bytes(_ count: Int64?) -> String {
        guard let count, count > 0 else { return "" }
        let value = Double(count)
        if count < 1024 {
            return "\(count) B"
        } else if count < 1024 * 1024 {
            return String(format: "%.0f KB", value / 1024.0)
        } else if count < 1024 * 1024 * 1024 {
            return String(format: "%.1f MB", value / 1_048_576.0)
        } else {
            return String(format: "%.2f GB", value / 1_073_741_824.0)
        }
    }

    static func speed(_ bytesPerSecond: Int64) -> String {
        guard bytesPerSecond > 0 else { return "" }
        return "\(bytes(bytesPerSecond))/s"
    }

    static func count(_ value: Int) -> String {
        if value >= 10_000 {
            let formatted = String(format: "%.1f万", Double(value) / 10_000.0)
            return formatted.replacingOccurrences(of: ".0万", with: "万")
        }
        return "\(value)"
    }

    static func supportsComments(platform: String, url: String) -> Bool {
        let lowerURL = url.lowercased()
        let isBili = platform.hasPrefix("B站")
            || lowerURL.contains("bilibili.com/")
            || lowerURL.contains("b23.tv/")
            || lowerURL.contains("bili2233.cn/")
        let isYouTube = platform.lowercased().contains("youtube")
            || lowerURL.contains("youtube.com/")
            || lowerURL.contains("youtu.be/")
        return isBili || isYouTube
    }

    static func isYouTube(platform: String, url: String) -> Bool {
        let lowerURL = url.lowercased()
        return platform.lowercased().contains("youtube")
            || lowerURL.contains("youtube.com/")
            || lowerURL.contains("youtu.be/")
    }

    /// Same as `pickByRes` on Android. `0` = no limit. Short previews are never chosen.
    static func bestOptionIndex(in options: [MediaOption], maxResolution: Int, saveData: Bool = false) -> Int {
        guard options.first?.isVideo == true else { return 0 }
        let videos = options.indices.filter { options[$0].isVideo && options[$0].preview != true }
        guard let first = videos.first else { return 0 }
        if maxResolution <= 0 && options[first].resolution == 0 { return first }
        let known = videos.filter { options[$0].resolution > 0 }
        let fitting = known.filter { maxResolution <= 0 || options[$0].resolution <= maxResolution }
        guard let highest = fitting.map({ options[$0].resolution }).max() else {
            // All are above the limit: the last row of the lowest one. Live streams without a size keep the site's order.
            return known.reversed().min { options[$0].resolution < options[$1].resolution }
                ?? (maxResolution > 0 ? videos.last ?? first : first)
        }
        let tier = fitting.filter { options[$0].resolution == highest }
        return tier.first { options[$0].isHighBitrate != saveData } ?? tier[0]
    }

    static func optionDisplayLabel(option: MediaOption, media: ParsedMedia, pickedImages: Set<Int>?) -> String {
        let base = option.shortLabel
        if option.kind == .gallery, let picked = pickedImages, !media.galleryImages.isEmpty {
            return "\(base)（已选 \(picked.count)/\(media.galleryImages.count) 张）"
        }
        return base
    }

    static func flagsSummary(_ flags: DownloadFlags) -> String {
        var parts: [String] = []
        if flags.subtitles { parts.append("字幕") }
        if flags.cover { parts.append("封面") }
        if flags.danmaku { parts.append("弹幕版") }
        if flags.uploadToCloud { parts.append("云盘") }
        return parts.isEmpty ? "仅视频" : parts.joined(separator: " · ")
    }
}

/// Thread-safe set of the runs that still count (one card can be parsed several times) so `onNote` callbacks never block on MainActor.
private final class ActiveCardRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []

    func insert(_ id: String) {
        lock.lock()
        ids.insert(id)
        lock.unlock()
    }

    func remove(_ id: String) {
        lock.lock()
        ids.remove(id)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        ids.removeAll()
        lock.unlock()
    }

    func contains(_ id: String) -> Bool {
        lock.lock()
        let result = ids.contains(id)
        lock.unlock()
        return result
    }
}

/// ViewModel contract for `HomeView` (owned and completed by WO-05).
@Observable
@MainActor
final class HomeViewModel {
    private var parseService: any ParseService
    private var downloadQueue: any DownloadQueue
    private var panEngine: any PanEngine
    /// Not used to record a parse: Python does that, under the video's own key.
    private var library: (any Library)?
    private var preferencesStore: (any PreferencesStore)?
    private var mediaSaver: (any MediaSaver)?
    private var storagePaths: StoragePaths

    private var didBindEnvironment = false
    private let activeCardRegistry = ActiveCardRegistry()

    var inputText: String = ""
    var cards: [HomeResultCard] = []
    var isProcessingInput: Bool = false
    var downloadDefaults: DownloadFlags = DownloadFlags(subtitles: true)

    var activeQualityCardID: String?
    var activeEpisodeSheet: PlaylistSheet?
    var isSwitchingEpisodeSource: Bool = false
    var activeGalleryCardID: String?
    var activeClipCardID: String?
    var activeCommentsCardID: String?
    var statusBannerMessage: String?

    var showFreshEmptyState: Bool = false
    var revealedCardID: String?

    // Comments export state
    var commentOptions: CommentFetchOptions = CommentFetchOptions()
    var commentProgress: CommentProgress?
    var commentResult: CommentFetchResult?
    var commentError: String?
    var isFetchingComments: Bool = false
    var isStoppingComments: Bool = false
    private var activeCommentJobID: String?

    private var batchCounter: Int = 0
    private var activeParseBatches: Int = 0
    private var isEnqueuingAll = false
    private var runCounter = 0
    private let parseSlots = AsyncSemaphore(limit: HomeViewModel.maxConcurrentVideoParses)
    private let slowParseSlots = AsyncSemaphore(limit: 1)
    @ObservationIgnored private lazy var stops = ParseStops { [weak self] in self?.cards ?? [] }
    @ObservationIgnored private lazy var lines = ParseLines { [weak self] url, place, busy in
        await self?.flow?.parseTurn(url: url, place: place, busy: busy) ?? 0
    }
    private var flow: (any ParseFlowService)? { parseService as? any ParseFlowService }
    /// A message to show once.
    var parseNotice: String?
    var humanCheck: HumanCheck?
    var isBatchQualityPresented = false
    private(set) var savedNotice: SavedNotice?

    /// Maximum number of concurrent video parse tasks per batch (PLAN.md §6).
    nonisolated static let maxConcurrentVideoParses = 3

    init(
        parseService: any ParseService = FakeParseService(),
        downloadQueue: any DownloadQueue = FakeDownloadQueue(),
        panEngine: any PanEngine = FakePanEngine(),
        library: (any Library)? = nil,
        preferencesStore: (any PreferencesStore)? = nil,
        mediaSaver: (any MediaSaver)? = nil,
        storagePaths: StoragePaths = .live()
    ) {
        self.parseService = parseService
        self.downloadQueue = downloadQueue
        self.panEngine = panEngine
        self.library = library
        self.preferencesStore = preferencesStore
        self.mediaSaver = mediaSaver
        self.storagePaths = storagePaths
    }

    /// Lazily wires protocol-typed services from `AppEnvironment` once on first view appearance.
    func bindIfNeeded(core: CoreServices, panEngine: any PanEngine) {
        guard !didBindEnvironment else { return }
        didBindEnvironment = true
        self.parseService = core.parseService
        self.downloadQueue = core.downloadQueue
        self.panEngine = panEngine
        self.library = core.library
        self.preferencesStore = core.preferencesStore
        self.mediaSaver = core.mediaSaver
        self.storagePaths = core.paths
        Task { [weak self] in
            for await _ in NetworkMoves.stream() { await self?.networkMoved() }
        }
        Task { [weak self, queue = core.downloadQueue] in
            for await event in await queue.events() {
                self?.rememberSavedFile(event)
                self?.announceSaved(event)
            }
        }
    }

    func loadDefaultPreferences() async {
        guard let preferencesStore else { return }
        let prefs = await preferencesStore.load()
        downloadDefaults = prefs.defaultDownloadFlags
    }

    // MARK: - Derived Card Summaries & Lookups

    var activeQualityCard: HomeResultCard? {
        activeQualityCardID.flatMap { id in cards.first { $0.id == id } }
    }

    var activeGalleryCard: HomeResultCard? {
        activeGalleryCardID.flatMap { id in cards.first { $0.id == id } }
    }

    var activeClipCard: HomeResultCard? {
        activeClipCardID.flatMap { id in cards.first { $0.id == id } }
    }

    var activeCommentsCard: HomeResultCard? {
        activeCommentsCardID.flatMap { id in cards.first { $0.id == id } }
    }

    var readyVideoCount: Int {
        cards.reduce(0) { count, card in
            if case .video = card.state { return count + 1 }
            return count
        }
    }

    var playlistCount: Int {
        cards.reduce(0) { count, card in
            if case .playlist = card.state { return count + 1 }
            return count
        }
    }

    var parsingCount: Int {
        cards.reduce(0) { count, card in
            if case .parsing = card.state { return count + 1 }
            return count
        }
    }

    var failedRetryableCount: Int {
        cards.reduce(0) { count, card in
            if case .error(let info) = card.state, !info.isDead { return count + 1 }
            return count
        }
    }

    // MARK: - Link Classification & Parsing

    private nonisolated static let panOrTorrentURLPattern =
        #"^(?:https?://(?:(?:pan|yun)\.baidu\.com/(?:s/|p/s/|share/|wap/)|pan\.quark\.cn/s/|(?:www\.)?(?:123pan\.com|123pan\.cn|123684\.com|123865\.com|123912\.com|123592\.com)/s/|\d+\.share\.123pan\.cn/|mega\.(?:nz|co\.nz|io)/|(?:www\.)?mypikpak\.(?:com|net)/s/)|magnet:\?|https?://[^?#\s]+\.torrent(?:[?#]|$))"#

    private nonisolated static let telegramURLPattern =
        #"^(?:https?://)?(?:www\.)?(?:t|telegram)\.(?:me|dog)/(?!(?:addstickers|addemoji|addtheme|addlist|share|proxy|socks|login|iv|setlanguage|bg|confirmphone|invoice|m|boost|giftcode|contact|nft|auth|web|k|a|z|dl|apps|blog|faq|privacy|tos|api|addstickerset|stickers|emoji)(?:[/?#]|$))[A-Za-z0-9_+]"#

    nonisolated static func isPanOrTorrentURL(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.range(of: panOrTorrentURLPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    nonisolated static func isTelegramURL(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower == "tg://saved" || lower.hasPrefix("tg://") {
            return true
        }
        return trimmed.range(of: telegramURLPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Serializes detected `PanLink`s into a newline-delimited payload preserving extraction codes (`pwd`)
    /// and Mega decryption keys so `PanView` / `PanEngine.detectAll` restores every field intact.
    nonisolated static func formatPanLinksPayload(_ links: [PanLink]) -> String {
        links.map { formatPanLinkLine($0) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    nonisolated static func formatTelegramLinksPayload(_ links: [TelegramLink]) -> String {
        links.map(\.url)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private nonisolated static func formatPanLinkLine(_ link: PanLink) -> String {
        let baseURL = link.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseURL.isEmpty else { return "" }

        var formatted = baseURL
        let pwd = link.pwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pwd.isEmpty {
            let lower = baseURL.lowercased()
            if (lower.hasPrefix("http://") || lower.hasPrefix("https://")),
               var components = URLComponents(string: baseURL) {
                var queryItems = components.queryItems ?? []
                let hasPwd = queryItems.contains { item in
                    let name = item.name.lowercased()
                    return (name == "pwd" || name == "password" || name == "passcode")
                        && !(item.value ?? "").isEmpty
                }
                if !hasPwd {
                    queryItems.append(URLQueryItem(name: "pwd", value: pwd))
                    components.queryItems = queryItems
                    if let updated = components.url?.absoluteString {
                        formatted = updated
                    } else {
                        formatted = "\(baseURL) 提取码: \(pwd)"
                    }
                }
            } else {
                formatted = "\(baseURL) 提取码: \(pwd)"
            }
        }

        if link.provider == .mega,
           let key = link.extra?["key"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !key.isEmpty,
           !formatted.contains("#") {
            formatted += " 密钥: \(key)"
        }

        return formatted
    }

    func classifyInput(_ rawText: String) async -> IntakeRouteResult {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none(reason: nil) }

        let unwrapped = await parseService.unwrapLinks(in: trimmed)

        async let tgTask = panEngine.tgDetect(text: unwrapped)
        async let panTask = panEngine.detectAll(text: unwrapped)
        async let urlTask = parseService.extractURLs(from: unwrapped)

        let tgLinks = await tgTask
        let panLinks = await panTask.filter { $0.provider != .telegram }
        let extractedURLs = await urlTask

        let claimedPanURLs = Set(panLinks.map { $0.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let claimedTGURLs = Set(tgLinks.map { $0.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let videoURLs = extractedURLs.filter { url in
            let normalized = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if claimedPanURLs.contains(normalized) || claimedTGURLs.contains(normalized) {
                return false
            }
            return !Self.isPanOrTorrentURL(url) && !Self.isTelegramURL(url)
        }

        let categoryCount = (!videoURLs.isEmpty ? 1 : 0) + (!panLinks.isEmpty ? 1 : 0) + (!tgLinks.isEmpty ? 1 : 0)
        if categoryCount > 1 {
            return .mixed(videoURLs: videoURLs, panLinks: panLinks, telegramLinks: tgLinks)
        }
        if !tgLinks.isEmpty { return .telegramLinks(tgLinks) }
        if !panLinks.isEmpty { return .panLinks(panLinks) }
        if !videoURLs.isEmpty { return .videoURLs(videoURLs) }

        let reason = await parseService.noLinkReason(for: trimmed)
        return .none(reason: reason)
    }

    func submitVideoURLs(_ urls: [String], probeCollection: Bool = true, autoResolution: Int? = nil) async {
        let cleaned = urls
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }

        showFreshEmptyState = false
        activeParseBatches += 1
        isProcessingInput = true
        defer {
            activeParseBatches = max(0, activeParseBatches - 1)
            isProcessingInput = activeParseBatches > 0
        }

        batchCounter += 1
        let batch = batchCounter

        // Insert placeholder cards immediately at the top while preserving intra-batch submission order.
        var newCards: [HomeResultCard] = []
        newCards.reserveCapacity(cleaned.count)
        for (offset, url) in cleaned.enumerated() {
            let card = HomeResultCard(
                sourceURL: url,
                batchNumber: batch,
                orderInBatch: offset,
                state: .parsing(waitingInQueue: false, note: "")
            )
            card.probesCollection = probeCollection
            card.autoResolution = autoResolution
            newCards.append(card)
        }
        cards.insert(contentsOf: newCards, at: 0)
        revealedCardID = newCards.first?.id

        await parseAll(newCards)
    }

    func retryCard(id: String) async {
        guard let card = cards.first(where: { $0.id == id }), !card.isParsing else { return }
        await lookAgain([card])
    }

    func retryAllFailed() async {
        await lookAgain(cards.filter { $0.errorInfo?.isDead == false })
    }

    // MARK: - Pausing and human checks

    var pausableCount: Int { cards.filter(\.isParsing).count }
    var queuedCount: Int { cards.filter { $0.isParsing && !$0.hasBegun }.count }
    var pausedCount: Int { cards.filter { $0.state == .paused }.count }

    func pauseParsing(cardID: String? = nil) {
        for card in cards where cardID == nil || card.id == cardID { _ = card.pause(nil) }
        lines.wake()
    }

    /// `busy`: only what this site stopped for too many requests.
    func resumeParsing(busy: String? = nil) async {
        await lookAgain(cards.toContinue(busy: busy))
    }

    func startHumanCheck(url: String, site: String, page: String) {
        humanCheck = HumanCheck(site: site, url: url, page: page)
    }

    /// The user passed the check of `site`: cards and downloads that waited for it go on.
    func humanCheckPassed(site: String) async {
        stops.verified(site)
        let waiting = cards.filter { $0.waits(for: site) || $0.asksForCheck(of: site) }
        let asked = HumanCheck.errorText(site: site)
        let tasks = await downloadQueue.tasks().filter { !asked.isEmpty && $0.errorMessage?.contains(asked) == true }
        for task in tasks {
            switch task.status {
            case .failed: await downloadQueue.retry(taskID: task.id)
            case .paused: await downloadQueue.resume(taskID: task.id)
            default: break
            }
        }
        parseNotice = waiting.isEmpty && tasks.isEmpty ? "验证做好了" : "验证做好了，正在接着来"
        await lookAgain(waiting)
    }

    func networkMoved() async {
        stops.moved()
        await flow?.networkMoved()
        lines.wake()
        if pausedCount > 0 { parseNotice = "网络已切换，可以点「继续解析」了" }
    }

    /// The user wants another try, without the wait after an earlier check.
    private func lookAgain(_ list: [HomeResultCard]) async {
        let all = list.withStopped(from: cards).filter { !$0.isParsing }
        guard !all.isEmpty else { return }
        activeParseBatches += 1
        isProcessingInput = true
        defer {
            activeParseBatches -= 1
            isProcessingInput = activeParseBatches > 0
        }
        await parseAll(all, again: true)
    }

    private func startRun(_ card: HomeResultCard) -> String {
        card.endRun?()
        runCounter += 1
        let run = "\(card.id)#\(runCounter)"
        activeCardRegistry.insert(run)
        card.endRun = { [activeCardRegistry, parseService] in
            activeCardRegistry.remove(run)
            Task { await parseService.cancel(cardID: run) }
        }
        card.hasBegun = false
        card.state = .parsing(waitingInQueue: false, note: "")
        stops.start(card)
        return run
    }

    /// Parses these cards together. Many links of one site wait in a line, see `ParseLines`.
    private func parseAll(_ list: [HomeResultCard], again: Bool = false) async {
        let returning = again ? list : []
        let at = stops.again(returning)
        let going = stops.going(except: list)
        let resuming = list.filter { $0.state == .paused && !going.contains($0.site) }.map(\.sourceURL)
        let runs = list.map { startRun($0) }
        var places = [ParsePlace](repeating: ParsePlace(), count: list.count)
        if let flow {
            if again { await flow.tryParsingNow(urls: list.map(\.sourceURL), resuming: resuming) }
            let plan = await flow.planBatch(urls: list.map(\.sourceURL))
            if plan.count == list.count { places = plan }
            for (index, card) in list.enumerated() {
                card.site = places[index].site
                places[index] = lines.rejoin(places[index], again: again && going.contains(card.site))
            }
            stops.again(returning, at: at)
            stops.begin(list, going: going, at: at)
        }
        await withTaskGroup(of: Void.self) { group in
            for (index, card) in list.enumerated() {
                let (run, place) = (runs[index], places[index])
                // On the main actor from the start, so that the lines keep the order of the cards.
                group.addTask { @MainActor [weak self] in await self?.ask(card, run: run, place: place) }
            }
        }
    }

    private func ask(_ card: HomeResultCard, run: String, place: ParsePlace) async {
        let registry = activeCardRegistry
        if !place.line.isEmpty {
            await lines.run(
                place, url: card.sourceURL,
                isWanted: { registry.contains(run) },
                say: { note in
                    guard registry.contains(run) else { return }
                    card.state = .parsing(waitingInQueue: !note.isEmpty, note: note)
                },
                work: { [weak self] in await self?.parseCard(card, run: run, more: true) }
            )
            return
        }
        let isSlow = await parseService.needsQueue(url: card.sourceURL)
        guard registry.contains(run) else { return }
        if isSlow { card.state = .parsing(waitingInQueue: true, note: "排队中（需逐个解析）") }
        let slots = isSlow ? slowParseSlots : parseSlots
        do { try await slots.acquire() } catch { return }
        await parseCard(card, run: run, more: false)
        await slots.release()
    }

    /// Copies a local `.torrent` file into the app cache directory off the main thread and hands its path to `panEngine`.
    func importTorrent(from sourceURL: URL) async throws -> (cachedURL: URL, panLinks: [PanLink]) {
        let cachedURL = try await TorrentImporter.importTorrent(
            from: sourceURL,
            cachesDirectory: storagePaths.caches
        )
        let detected = await panEngine.detectAll(text: cachedURL.path).filter { $0.provider != .telegram }
        return (cachedURL, detected)
    }

    func removeCard(id: String, animation: Animation? = nil) async {
        cards.first { $0.id == id }?.endRun?()
        lines.wake()
        let applyRemoval = {
            self.cards.removeAll { $0.id == id }
            if self.activeQualityCardID == id { self.activeQualityCardID = nil }
            if self.activeGalleryCardID == id { self.activeGalleryCardID = nil }
            if self.activeClipCardID == id { self.activeClipCardID = nil }
            if self.activeCommentsCardID == id { self.activeCommentsCardID = nil }
        }
        if let animation {
            withAnimation(animation, applyRemoval)
        } else {
            applyRemoval()
        }
    }

    func clearAllCards() async {
        cards.forEach { $0.endRun?() }
        cards.removeAll()
        lines.wake()
        activeQualityCardID = nil
        activeGalleryCardID = nil
        activeClipCardID = nil
        activeCommentsCardID = nil
    }

    // MARK: - Option / Gallery / Clip / Enqueue

    func selectOption(cardID: String, optionIndex: Int) {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, _, let picked) = card.state else { return }
        let safeIndex = media.options.indices.contains(optionIndex) ? optionIndex : 0
        card.state = .video(media, selectedOptionIndex: safeIndex, pickedImages: picked)
    }

    func updatePickedImages(cardID: String, picked: Set<Int>?) {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, let optionIndex, _) = card.state else { return }
        card.state = .video(media, selectedOptionIndex: optionIndex, pickedImages: picked)
    }

    func updateClipRange(cardID: String, range: TimeRangeSeconds?) {
        guard let card = cards.first(where: { $0.id == cardID }) else { return }
        card.lastClipRange = range
    }

    func enqueueCard(
        cardID: String,
        optionIndex: Int? = nil,
        flags: DownloadFlags? = nil,
        clipRange: TimeRangeSeconds? = nil
    ) async throws -> DownloadTaskRecord? {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, let selectedIndex, let picked) = card.state else { return nil }
        guard !card.isEnqueuing else { return nil }
        card.isEnqueuing = true
        defer { card.isEnqueuing = false }
        let idx = optionIndex ?? selectedIndex
        let resolvedFlags = flags ?? downloadDefaults
        if let clipRange { card.lastClipRange = clipRange }
        let record = try await downloadQueue.enqueue(
            media: media,
            optionIndex: idx,
            flags: resolvedFlags,
            clipRange: clipRange,
            pickedImageIndices: picked?.sorted()
        )
        card.enqueuedCount += 1
        card.enqueuedTaskIDs.insert(record.id)
        return record
    }

    struct EnqueueAllResult: Equatable {
        var enqueued = 0
        var skipped = 0
        var failed = 0
    }

    /// Adds every ready card that has no download of its own yet. Nil when an earlier tap is still being handled.
    func enqueueAllReady() async -> EnqueueAllResult? {
        guard !isEnqueuingAll else { return nil }
        isEnqueuingAll = true
        defer { isEnqueuingAll = false }
        var result = EnqueueAllResult()
        for card in cards where card.parsedMedia != nil {
            if await hasOwnDownload(card) {
                result.skipped += 1
                continue
            }
            do {
                if try await enqueueCard(cardID: card.id) != nil {
                    result.enqueued += 1
                } else {
                    result.skipped += 1 // just added by its own button, or removed
                }
            } catch {
                result.failed += 1
            }
        }
        return result
    }

    /// False again once the card's downloads failed, were cancelled, or their files are gone.
    private func hasOwnDownload(_ card: HomeResultCard) async -> Bool {
        let known = card.enqueuedTaskIDs
        let tasks = await downloadQueue.tasks().filter { known.contains($0.id) }
        // Added by its own button while the list was read.
        if card.isEnqueuing || card.enqueuedTaskIDs != known || card.isSaveConfirmed { return true }
        // A save that Photos could not confirm waits for the user's answer; another copy could be a duplicate.
        if tasks.contains(where: { $0.status.isActive || $0.status == .paused || $0.needsPhotoConfirmation }) {
            return true
        }
        for uri in Set(card.savedFiles.keys).union(tasks.compactMap(\.savedURI)) {
            if let asset = await mediaSaver?.resolveAsset(savedURI: uri), asset != .missing { return true }
        }
        return card.isEnqueuing || card.enqueuedTaskIDs != known
    }

    // MARK: - Episodes / Collections / Bilibili Favorites

    func openEpisodeSheet(forKey key: String) async throws {
        activeEpisodeSheet = try await parseService.collectionEntries(key: key)
    }

    func openPlaylistSheet(_ sheet: PlaylistSheet) {
        activeEpisodeSheet = sheet
    }

    func openBiliFavorites() async throws {
        activeEpisodeSheet = try await parseService.biliFavorites()
    }

    func switchEpisodeSource(key: String, source: String) async throws {
        isSwitchingEpisodeSource = true
        defer { isSwitchingEpisodeSource = false }
        let entries = try await parseService.collectionSwitch(key: key, source: source)
        guard let current = activeEpisodeSheet else { return }
        activeEpisodeSheet = current.switchingSource(to: source, entries: entries)
    }

    /// Adds selected episodes from `EpisodePickerSheet` to Home cards and optionally auto-enqueues them.
    func submitEpisodes(
        _ episodes: [EpisodeEntry],
        autoDownload: Bool,
        targetMaxResolution: Int
    ) async -> Int {
        let urls = episodes.map(\.url).filter { !$0.isEmpty }
        guard !urls.isEmpty else { return 0 }

        let beforeIDs = Set(cards.map(\.id))
        // A card that waits for a human check downloads later, when it is parsed.
        await submitVideoURLs(urls, probeCollection: false, autoResolution: autoDownload ? targetMaxResolution : nil)
        return cards.filter { !beforeIDs.contains($0.id) && $0.enqueuedCount > 0 }.count
    }

    // MARK: - Open Downloaded File

    /// Finds the newest file still present for this card. `videoKey` alone identifies a video: several
    /// on one page can share both link and title, so History rows are not matched by those.
    func downloadedMedia(cardID: String) async -> DownloadedMediaLookup {
        guard let card = cards.first(where: { $0.id == cardID }), let media = card.parsedMedia else {
            return .notReady(started: false)
        }
        let videoKey = media.videoKey ?? ""
        let tasks = await downloadQueue.tasks().filter {
            card.enqueuedTaskIDs.contains($0.id) || (!videoKey.isEmpty && $0.mediaKey == videoKey)
        }

        var saved: [(uri: String, date: Date)] = card.savedFiles.map { ($0.key, $0.value) }
        saved += tasks.compactMap { task in task.savedURI.map { ($0, task.updatedAt) } }
        saved += media.historyHits.map { ($0.uri, Date(timeIntervalSince1970: $0.timestamp)) }

        for entry in saved.sorted(by: { $0.date > $1.date }) where !entry.uri.isEmpty {
            let asset = await mediaSaver?.resolveAsset(savedURI: entry.uri) ?? .missing
            if asset != .missing { return .found(asset) }
        }
        if tasks.contains(where: { $0.status.isActive || $0.status == .paused || $0.status == .failed }) {
            return .notReady(started: true)
        }
        let wasDownloaded = !saved.isEmpty || card.isSaveConfirmed || tasks.contains { $0.status == .done }
        return wasDownloaded ? .missing : .notReady(started: false)
    }

    /// Finishes that follow each other within the time a toast stays become one count, not a row of toasts.
    func announceSaved(_ event: DownloadQueueEvent, now: Date = Date()) {
        guard case .taskCompleted(_, let message) = event, !message.isEmpty else { return }
        let isFollowUp = savedNotice.map { now.timeIntervalSince($0.date) < SavedNotice.lifetime } ?? false
        let count = isFollowUp ? (savedNotice?.count ?? 0) + 1 : 1
        savedNotice = SavedNotice(text: count == 1 ? message : "✓ \(count) 个下载都已保存", count: count, date: now)
    }

    /// A finished task may be cleared from the list before its card is used again.
    func rememberSavedFile(_ event: DownloadQueueEvent) {
        let record: DownloadTaskRecord
        switch event {
        case .taskCompleted(let done, _), .taskUpdated(let done): record = done
        default: return
        }
        guard record.status == .done else { return }
        for card in cards where card.enqueuedTaskIDs.contains(record.id) {
            if let uri = record.savedURI {
                card.savedFiles[uri] = record.updatedAt
            } else {
                card.isSaveConfirmed = true
            }
        }
    }

    // MARK: - Cover Save

    func saveCover(cardID: String) async throws -> URL {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, _, _) = card.state else {
            throw PythonBridgeError.remoteError(code: "no_card", message: "找不到对应的视频卡片")
        }
        card.isSavingCover = true
        defer { card.isSavingCover = false }

        let coversDir = storagePaths.documentsCategoryDir(.covers)
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        }.value
        let downloadedURL = try await parseService.downloadCover(mediaKey: media.key, outputDirectory: coversDir)
        if let mediaSaver {
            let safeName = mediaSaver.safeFilename(media.title, maxLength: 60)
            let ext = downloadedURL.pathExtension.isEmpty ? "jpg" : downloadedURL.pathExtension
            return try await mediaSaver.saveExtra(fileURL: downloadedURL, category: .covers, filename: "\(safeName).\(ext)")
        }
        return downloadedURL
    }

    // MARK: - Comments Export

    func openComments(cardID: String) {
        if activeCommentsCardID != cardID && !isFetchingComments {
            commentProgress = nil
            commentResult = nil
            commentError = nil
        }
        activeCommentsCardID = cardID
    }

    func startCommentsExport(for cardID: String, options: CommentFetchOptions? = nil) async {
        guard !isFetchingComments,
              let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, _, _) = card.state else { return }

        let resolvedOptions = options ?? commentOptions
        commentOptions = resolvedOptions
        isFetchingComments = true
        isStoppingComments = false
        commentError = nil
        commentResult = nil
        commentProgress = CommentProgress(stage: "正在准备抓取评论…")

        let jobID = UUID().uuidString
        activeCommentJobID = jobID

        let outputRoot = storagePaths.documentsCategoryDir(.comments)
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)
        }.value

        do {
            let result = try await parseService.fetchComments(
                url: media.sourceURL,
                options: resolvedOptions,
                outputRoot: outputRoot,
                jobID: jobID,
                onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.commentProgress = progress
                    }
                }
            )
            commentResult = result
        } catch {
            commentError = error.localizedDescription
        }

        isFetchingComments = false
        isStoppingComments = false
        activeCommentJobID = nil
    }

    func stopCommentsExport() async {
        guard let jobID = activeCommentJobID, !isStoppingComments else { return }
        isStoppingComments = true
        await parseService.cancelComments(jobID: jobID)
    }

    // MARK: - Internal Parse Execution

    private func parseCard(_ card: HomeResultCard, run: String, more: Bool) async {
        let registry = activeCardRegistry
        guard registry.contains(run) else { return }
        stops.sent(card)
        card.state = .parsing(waitingInQueue: false, note: "")
        let onNote: @Sendable (String) -> Bool = { text in
            let alive = registry.contains(run)
            if alive {
                Task { @MainActor in
                    guard registry.contains(run), card.isParsing else { return }
                    card.state = .parsing(waitingInQueue: false, note: text)
                }
            }
            return alive
        }
        let (url, probe) = (card.sourceURL, card.probesCollection)
        do {
            let outcome = if let flow {
                try await flow.parseOutcome(url: url, probeCollection: probe, cardID: run, more: more, onNote: onNote)
            } else {
                try await parseService.parseOutcome(url: url, probeCollection: probe, cardID: run, onNote: onNote)
            }
            guard registry.contains(run) else { return }
            finishRun(card, run)
            stops.ok(card)
            await show(outcome, in: card)
        } catch {
            guard registry.contains(run) else { return }
            if case PythonBridgeError.cancelled = error { return } // removed or paused
            let info = error as? ParseErrorInfo ?? ParseErrorInfo(title: "解析失败", body: error.localizedDescription)
            await fail(card, run: run, with: info)
        }
    }

    private func finishRun(_ card: HomeResultCard, _ run: String) {
        activeCardRegistry.remove(run)
        card.endRun = nil
    }

    private func fail(_ card: HomeResultCard, run: String, with info: ParseErrorInfo) async {
        let atHand = info.stop == 0 ? [] : await flow?.urlsAtHand(cards.filter(\.isParsing).map(\.sourceURL)) ?? []
        guard activeCardRegistry.contains(run) else { return }
        finishRun(card, run)
        if stops.isEarly(card, level: info.stop) {
            if stops.join(card) {
                tellStopped(card.site)
            } else {
                Task { await parseAll([card]) } // not awaited: the line this runs in would wait for itself
            }
            return
        }
        let isGate = info.stop == 2
        let why = ParseStop(
            why: info.title, site: card.site, isGate: isGate, url: isGate ? card.sourceURL : "", page: isGate ? info.page : "")
        if stops.failed(card, level: info.stop, why: why, atHand: atHand) != nil { card.state = .error(info) }
        if info.stop > 0 {
            lines.wake()
            tellStopped(card.site)
        }
    }

    private func tellStopped(_ site: String) {
        if let news = stops.news(site) { parseNotice = news }
    }

    private func show(_ outcome: ParseOutcome, in card: HomeResultCard) async {
        var videos: [ParsedMedia] = []
        var playlist: PlaylistSheet?
        switch outcome {
        case .video(let media): videos = [media]
        case .multipleVideos(let list): videos = list
        case .playlist(let sheet):
            card.state = .playlist(sheet)
            return
        case .videosAndPlaylist(let list, let sheet): (videos, playlist) = (list, sheet)
        }
        prefetchCovers(for: videos)
        var shown: [HomeResultCard] = []
        if let first = videos.first {
            card.state = .video(first, selectedOptionIndex: 0, pickedImages: nil)
            shown = [card]
        } else if let playlist {
            card.state = .playlist(playlist)
        } else {
            card.state = .error(ParseErrorInfo(title: "未找到可下载的视频", body: ""))
        }
        if let anchor = cards.firstIndex(where: { $0.id == card.id }) {
            let extras = videos.dropFirst().enumerated().map { offset, extra in
                let extraCard = HomeResultCard(
                    sourceURL: extra.sourceURL,
                    batchNumber: card.batchNumber,
                    orderInBatch: card.orderInBatch + offset + 1,
                    state: .video(extra, selectedOptionIndex: 0, pickedImages: nil)
                )
                extraCard.probesCollection = card.probesCollection
                extraCard.autoResolution = card.autoResolution
                return extraCard
            }
            cards.insert(contentsOf: extras, at: anchor + 1)
            shown += extras
        }
        if let playlist { activeEpisodeSheet = playlist }
        for card in shown {
            guard let resolution = card.autoResolution, let media = card.parsedMedia else { continue }
            card.autoResolution = nil
            let index = HomeFormatting.bestOptionIndex(in: media.options, maxResolution: resolution)
            selectOption(cardID: card.id, optionIndex: index)
            let tag = media.options.indices.contains(index) ? media.options[index].tag : ""
            if media.historyHits.contains(where: { $0.quality == tag }) { continue } // downloaded before, as on Android
            _ = try? await enqueueCard(cardID: card.id, optionIndex: index)
        }
    }

    private func prefetchCovers(for items: [ParsedMedia]) {
        let coverURLs = items.compactMap(\.coverURL)
        if !coverURLs.isEmpty {
            CoverImagePipeline.startPrefetching(urls: coverURLs, targetSize: CGSize(width: 112, height: 64))
        }
        let stripThumbURLs = items.flatMap { media in
            media.galleryImages.prefix(4).compactMap { item in
                URL(string: item.thumbnailURL.isEmpty ? item.originalURL : item.thumbnailURL)
            }
        }
        if !stripThumbURLs.isEmpty {
            CoverImagePipeline.startPrefetching(urls: stripThumbURLs, targetSize: CGSize(width: 36, height: 36))
        }
    }
}
