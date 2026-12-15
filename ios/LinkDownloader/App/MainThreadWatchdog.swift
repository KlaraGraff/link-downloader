import Foundation
import os
#if canImport(MetricKit) && os(iOS)
import MetricKit
#endif

/// Debug main-thread responsiveness watchdog (PLAN.md §6 / WO-08).
/// Pings `DispatchQueue.main` from a background timer and logs whenever the main thread stalls
/// longer than `thresholdMs` (default 100 ms).
final class MainThreadWatchdog: @unchecked Sendable {
    static let shared = MainThreadWatchdog()

    private static let logger = Logger(
        subsystem: "io.github.klaragraff.linkdownloader",
        category: "MainThreadWatchdog"
    )

    private let thresholdMs: Double
    private let pollIntervalMs: Double
    private let queue = DispatchQueue(
        label: "io.github.klaragraff.linkdownloader.watchdog",
        qos: .utility
    )

    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var isRunning = false
    private var pendingPingStart: CFAbsoluteTime?
    private var loggedCurrentStall = false
    private var _stallCount = 0
    private var _maxStallMs: Double = 0

    init(thresholdMs: Double = 100.0, pollIntervalMs: Double = 50.0) {
        self.thresholdMs = max(10.0, thresholdMs)
        self.pollIntervalMs = max(10.0, pollIntervalMs)
    }

    var stallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stallCount
    }

    var maxStallMs: Double {
        lock.lock()
        defer { lock.unlock() }
        return _maxStallMs
    }

    func resetStats() {
        lock.lock()
        _stallCount = 0
        _maxStallMs = 0
        lock.unlock()
    }

    func start() {
        lock.lock()
        guard !isRunning else {
            lock.unlock()
            return
        }
        isRunning = true
        pendingPingStart = nil
        loggedCurrentStall = false

        let source = DispatchSource.makeTimerSource(queue: queue)
        let intervalNs = Int(pollIntervalMs * 1_000_000)
        source.schedule(
            deadline: .now() + .milliseconds(Int(pollIntervalMs)),
            repeating: .nanoseconds(intervalNs),
            leeway: .milliseconds(10)
        )
        source.setEventHandler { [weak self] in
            self?.tick()
        }
        timer = source
        lock.unlock()

        source.resume()
        Self.logger.debug("Main-thread watchdog started (threshold=\(self.thresholdMs, privacy: .public) ms)")
    }

    func stop() {
        lock.lock()
        let source = timer
        timer = nil
        isRunning = false
        pendingPingStart = nil
        loggedCurrentStall = false
        lock.unlock()

        source?.cancel()
    }

    private func tick() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }

        if let started = pendingPingStart {
            let elapsedMs = (now - started) * 1000.0
            if elapsedMs >= thresholdMs {
                if elapsedMs > _maxStallMs {
                    _maxStallMs = elapsedMs
                }
                if !loggedCurrentStall {
                    loggedCurrentStall = true
                    _stallCount += 1
                    let count = _stallCount
                    lock.unlock()
                    Self.logger.warning(
                        "Main thread stall detected: \(Int(elapsedMs), privacy: .public) ms (threshold=\(Int(self.thresholdMs), privacy: .public) ms, totalStalls=\(count, privacy: .public))"
                    )
                    return
                }
            }
            lock.unlock()
            return
        }

        pendingPingStart = now
        loggedCurrentStall = false
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let finished = CFAbsoluteTimeGetCurrent()
            self.lock.lock()
            let started = self.pendingPingStart
            self.pendingPingStart = nil
            let alreadyLogged = self.loggedCurrentStall
            self.loggedCurrentStall = false
            if let started {
                let elapsedMs = (finished - started) * 1000.0
                if elapsedMs > self._maxStallMs {
                    self._maxStallMs = elapsedMs
                }
                if elapsedMs >= self.thresholdMs && !alreadyLogged {
                    self._stallCount += 1
                    let count = self._stallCount
                    self.lock.unlock()
                    Self.logger.warning(
                        "Main thread stall resolved: \(Int(elapsedMs), privacy: .public) ms (totalStalls=\(count, privacy: .public))"
                    )
                    return
                }
            }
            self.lock.unlock()
        }
    }
}

#if canImport(MetricKit) && os(iOS)
/// Subscribes to `MXMetricManager` to log hang diagnostics and launch metrics (PLAN.md §6 / WO-08).
final class MetricKitHangObserver: NSObject, MXMetricManagerSubscriber {
    static let shared = MetricKitHangObserver()

    private static let logger = Logger(
        subsystem: "io.github.klaragraff.linkdownloader",
        category: "MetricKit"
    )

    private var isSubscribed = false

    func start() {
        guard !isSubscribed else { return }
        isSubscribed = true
        MXMetricManager.shared.add(self)
        Self.logger.debug("MetricKit hang diagnostic subscriber registered")
    }

    func stop() {
        guard isSubscribed else { return }
        isSubscribed = false
        MXMetricManager.shared.remove(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            if let hangs = payload.hangDiagnostics, !hangs.isEmpty {
                for hang in hangs {
                    let durationSeconds = hang.hangDuration.converted(to: .seconds).value
                    Self.logger.warning(
                        "MetricKit hang diagnostic: duration=\(durationSeconds, privacy: .public)s, version=\(hang.applicationVersion, privacy: .public)"
                    )
                }
            }
            if let crashes = payload.crashDiagnostics, !crashes.isEmpty {
                Self.logger.error(
                    "MetricKit crash diagnostics received: count=\(crashes.count, privacy: .public)"
                )
            }
        }
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            if let launch = payload.applicationLaunchMetrics {
                let firstDrawBuckets = launch.histogrammedTimeToFirstDraw.bucketEnumerator.allObjects.count
                Self.logger.info(
                    "MetricKit launch metrics received (firstDrawBuckets=\(firstDrawBuckets, privacy: .public))"
                )
            }
            if let responsiveness = payload.applicationResponsivenessMetrics {
                let hangBuckets = responsiveness.histogrammedApplicationHangTime.bucketEnumerator.allObjects.count
                Self.logger.info(
                    "MetricKit responsiveness metrics received (hangBuckets=\(hangBuckets, privacy: .public))"
                )
            }
        }
    }
}
#endif
