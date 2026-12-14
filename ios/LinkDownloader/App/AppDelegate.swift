import Darwin
import UIKit
import os

/// Application delegate prepared for M7 background URLSession events and BGTaskScheduler registration (PLAN.md §4 / §8).
final class AppDelegate: NSObject, UIApplicationDelegate {
    private static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "Lifecycle")

    static var didFinishLaunchingTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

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
        // TODO (M7, PLAN.md §8): Register BGContinuedProcessingTask / BGProcessingTask identifiers here.
        Self.logger.debug("AppDelegate didFinishLaunching")
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        // TODO (M7, PLAN.md §8): Forward to CoreKit BackgroundTransfer.reconcilePendingChunks() and call completionHandler.
        Self.logger.debug("Background URLSession wake for identifier: \(identifier, privacy: .public)")
        completionHandler()
    }
}
