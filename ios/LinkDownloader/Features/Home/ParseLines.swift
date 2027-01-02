import CoreKit
import Foundation

/// One line per site for links added together, so that the site does not take the app for a machine (`ParseLines.kt`).
/// How long to wait, and whether to wait for the one before, is decided in app/pacing.py (`turn`).
@MainActor
final class ParseLines {
    typealias Turn = @Sendable (_ url: String, _ place: ParsePlace, _ busy: Int) async -> Double

    private struct Job {
        let url: String
        let many: Int
        let isWanted: @MainActor () -> Bool
        /// Where it stands in the line; empty = its turn.
        let say: @MainActor (String) -> Void
        let run: @MainActor () async -> Void
        let done: CheckedContinuation<Void, Never>
    }

    private final class Line {
        var jobs: [Job] = []
        var many = 0
        private var isSignalled = false
        private var sleeper: Task<Void, Never>?

        @MainActor
        func signal() {
            isSignalled = true
            sleeper?.cancel()
        }

        @MainActor
        func wait(atMost seconds: Double) async {
            if !isSignalled {
                let sleeper = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
                self.sleeper = sleeper
                await sleeper.value
                self.sleeper = nil
            }
            isSignalled = false
        }
    }

    private var lines: [String: Line] = [:]
    private let turn: Turn

    init(turn: @escaping Turn) {
        self.turn = turn
    }

    var isIdle: Bool { lines.isEmpty }

    /// Look at the lines again at once, after a pause, a removal or a network change.
    func wake() {
        lines.values.forEach { $0.signal() }
    }

    /// A card that is continued or retried goes to the end of its site's line, if there is one.
    func rejoin(_ place: ParsePlace, again: Bool) -> ParsePlace {
        guard again, let line = lines[place.site] else { return place }
        return ParsePlace(line: place.site, many: max(place.many, line.many), site: place.site)
    }

    /// Returns when the job has run, or is no longer wanted.
    func run(
        _ place: ParsePlace, url: String,
        isWanted: @escaping @MainActor () -> Bool,
        say: @escaping @MainActor (String) -> Void,
        work: @escaping @MainActor () async -> Void
    ) async {
        await withCheckedContinuation { done in
            let job = Job(url: url, many: place.many, isWanted: isWanted, say: say, run: work, done: done)
            if let line = lines[place.line] {
                say("排队中，前面还有 \(line.jobs.count + 1) 个")
                line.many = max(line.many, place.many)
                line.jobs.append(job)
                return
            }
            let line = Line()
            line.jobs = [job]
            line.many = place.many
            lines[place.line] = line
            Task { await serve(line, site: place.line) }
        }
    }

    private func serve(_ line: Line, site: String) async {
        var busy = 0
        while true {
            let gone = line.jobs.filter { !$0.isWanted() } // removed and paused cards take no time
            line.jobs.removeAll { !$0.isWanted() }
            gone.forEach { $0.done.resume() }
            let next = line.jobs.first
            if next == nil && busy == 0 { break } // only after the last one: another may still be added behind it
            var left = 1.0
            if let next {
                left = await turn(next.url, ParsePlace(line: site, many: next.many, site: site), busy)
                guard next.isWanted() else { continue }
            }
            if let next, left <= 0 {
                line.jobs.removeFirst()
                next.say("")
                busy += 1
                Task {
                    await next.run()
                    busy -= 1
                    next.done.resume()
                    line.signal()
                }
            }
            for (index, job) in line.jobs.enumerated() {
                job.say(index + busy > 0 ? "排队中，前面还有 \(index + busy) 个" : "\(Int(left.rounded(.up))) 秒后开始解析")
            }
            if left > 0 { await line.wait(atMost: min(left, 1)) }
        }
        lines[site] = nil
    }
}
