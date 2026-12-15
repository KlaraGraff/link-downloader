import BackgroundTasks
import CoreKit
import Darwin
import UIKit
import os

/// Application delegate wiring BGTaskScheduler registration, background URLSession wakeups,
/// and Debug responsiveness diagnostics (PLAN.md §4 / §6 / §8 / WO-08).
final class AppDelegate: NSObject, UIApplicationDelegate {
    static let processingTaskIdentifier: String = {
        let bundleID = Bundle.main.bundleIdentifier ?? "io.github.klaragraff.linkdownloader"
        return "\(bundleID).processing"
    }()

    private nonisolated static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "Lifecycle")

    static var didFinishLaunchingTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    /// Injectable for tests; defaults to `AppEnvironment.sharedLive.core.backgroundTransfer`.
    var backgroundTransfer: (any BackgroundTransfer)?

    /// Kernel process start timestamp (`kp_proc.p_starttime`) for accurate cold-start measurement.
    static func elapsedSinceProcessStartMs() -> Int {
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let status = sysctl(&mib, UInt32(mib.count), &kinfo, &size, nil, 0)
        guard status == 0 else { return -1 }
        let start = kinfo.kp_proc.p_starttime
        let startSeconds = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000.0
        var now = timeval()
        gettimeofday(&now, nil)
        let nowSeconds = Double(now.tv_sec) + Double(now.tv_usec) / 1_000_000.0
        return max(0, Int((nowSeconds - startSeconds) * 1000.0))
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Self.didFinishLaunchingTime = CFAbsoluteTimeGetCurrent()

        let activeTransfer = backgroundTransfer ?? AppEnvironment.sharedLive.core.backgroundTransfer
        backgroundTransfer = activeTransfer

        // Note: Per iOS 26+ BGTaskScheduler rules, `io.github.klaragraff.linkdownloader.download.*`
        // stays in Info.plist `BGTaskSchedulerPermittedIdentifiers` while each concrete task ID is
        // registered on demand right before `BGContinuedProcessingTaskRequest` submission.
        // Standard BGProcessingTask registration for background chunk reconciliation:
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.processingTaskIdentifier,
            using: nil
        ) { [weak self] task in
            self?.handleBackgroundProcessingTask(task)
        }

        #if DEBUG
        MainThreadWatchdog.shared.start()
        #if canImport(MetricKit) && os(iOS)
        MetricKitHangObserver.shared.start()
        #endif
        #endif

        Self.logger.debug("AppDelegate didFinishLaunching complete")
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        Self.logger.notice("Background URLSession wake for identifier: \(identifier, privacy: .public)")
        let transfer = backgroundTransfer ?? AppEnvironment.sharedLive.core.backgroundTransfer
        let box = SendableCompletionBox(completionHandler)
        Task.detached(priority: .utility) {
            await transfer.handleBackgroundSessionEvents(identifier: identifier) {
                box.call()
            }
        }
    }

    private func handleBackgroundProcessingTask(_ task: BGTask) {
        let transfer = backgroundTransfer ?? AppEnvironment.sharedLive.core.backgroundTransfer
        let work = Task.detached(priority: .utility) {
            do {
                _ = try await transfer.reconcilePendingChunks()
                task.setTaskCompleted(success: true)
            } catch {
                Self.logger.warning("Background processing reconciliation failed: \(error.localizedDescription, privacy: .public)")
                task.setTaskCompleted(success: false)
            }
        }
        task.expirationHandler = {
            work.cancel()
            task.setTaskCompleted(success: false)
        }
    }
}

private final class SendableCompletionBox: @unchecked Sendable {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }
    func call() {
        handler()
    }
}
