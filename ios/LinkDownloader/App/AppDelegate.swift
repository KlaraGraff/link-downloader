import BackgroundTasks
import CoreKit
import Darwin
import UIKit
import os

/// Application delegate wiring BGTaskScheduler registration, background URLSession wakeups,
/// and Debug responsiveness diagnostics (PLAN.md §4 / §6 / §8 / WO-08).
final class AppDelegate: NSObject, UIApplicationDelegate {
    nonisolated static let backgroundHandoffTaskName = "LinkDownloader.BackgroundHandoff"

    static let processingTaskIdentifier: String = {
        let bundleID = Bundle.main.bundleIdentifier ?? "io.github.klaragraff.linkdownloader"
        return "\(bundleID).processing"
    }()

    private nonisolated static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "Lifecycle")

    static var didFinishLaunchingTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    /// Injectable for tests; defaults to `AppEnvironment.sharedLive.core.backgroundTransfer`.
    var backgroundTransfer: (any BackgroundTransfer)?

    /// Injectable for tests; defaults to `AppEnvironment.sharedLive`.
    weak var appEnvironment: AppEnvironment?

    /// Injectable notification center for tests; defaults to `.default`.
    var notificationCenter: NotificationCenter = .default

    /// Injectable background task assertion hooks for tests.
    var beginBackgroundTask: BackgroundHandoffAssertion.TaskStarter = { name, expirationHandler in
        UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expirationHandler)
    }
    var endBackgroundTask: BackgroundHandoffAssertion.TaskEnder = { taskID in
        UIApplication.shared.endBackgroundTask(taskID)
    }

    private var didEnterBackgroundObserver: NSObjectProtocol?

    deinit {
        if let observer = didEnterBackgroundObserver {
            notificationCenter.removeObserver(observer)
        }
    }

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
        registerDidEnterBackgroundObserver()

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

    /// Registers a synchronous (`queue: nil`) main-thread observer for `UIApplication.didEnterBackgroundNotification`
    /// so background task assertions are acquired immediately before SwiftUI `scenePhase` hops (multi-scene safe).
    func registerDidEnterBackgroundObserver() {
        guard didEnterBackgroundObserver == nil else { return }
        didEnterBackgroundObserver = notificationCenter.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleDidEnterBackgroundNotification()
        }
    }

    private func handleDidEnterBackgroundNotification() {
        let deliverOnMain: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            let assertion = BackgroundHandoffAssertion.begin(
                name: Self.backgroundHandoffTaskName,
                beginTask: self.beginBackgroundTask,
                endTask: self.endBackgroundTask
            )
            let targetEnvironment = self.appEnvironment ?? AppEnvironment.sharedLive
            targetEnvironment.handleDidEnterBackground(assertion: assertion)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(deliverOnMain)
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated(deliverOnMain)
            }
        }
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

/// Thread-safe, idempotent wrapper around a synchronously acquired `UIApplication` background task assertion.
final class BackgroundHandoffAssertion: @unchecked Sendable {
    typealias TaskStarter = @MainActor (
        _ name: String,
        _ expirationHandler: @escaping @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier
    typealias TaskEnder = @MainActor (UIBackgroundTaskIdentifier) -> Void

    private let lock = NSLock()
    private var _isExpired = false
    private var _ended = false
    private var _taskID: UIBackgroundTaskIdentifier = .invalid
    private let endTask: TaskEnder

    var isExpired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isExpired
    }

    var isValid: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _taskID != .invalid && !_ended && !_isExpired
    }

    var taskIdentifier: UIBackgroundTaskIdentifier {
        lock.lock()
        defer { lock.unlock() }
        return _taskID
    }

    private init(endTask: @escaping TaskEnder) {
        self.endTask = endTask
    }

    @MainActor
    static func begin(
        name: String = AppDelegate.backgroundHandoffTaskName,
        beginTask: TaskStarter = { name, onExpire in
            UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: onExpire)
        },
        endTask: @escaping TaskEnder = { id in
            UIApplication.shared.endBackgroundTask(id)
        }
    ) -> BackgroundHandoffAssertion {
        let assertion = BackgroundHandoffAssertion(endTask: endTask)
        let acquiredID = beginTask(name) { [weak assertion] in
            assertion?.markExpiredAndEnd()
        }
        assertion.attach(taskID: acquiredID)
        return assertion
    }

    @MainActor
    private func attach(taskID acquiredID: UIBackgroundTaskIdentifier) {
        let shouldEndImmediately: Bool
        lock.lock()
        if _ended || _isExpired {
            shouldEndImmediately = (acquiredID != .invalid)
            _taskID = .invalid
            _ended = true
        } else {
            _taskID = acquiredID
            shouldEndImmediately = false
        }
        lock.unlock()

        if shouldEndImmediately {
            endTask(acquiredID)
        }
    }

    func markExpiredAndEnd() {
        finish(markExpired: true)
    }

    func end() {
        finish(markExpired: false)
    }

    private func finish(markExpired: Bool) {
        let idToEnd: UIBackgroundTaskIdentifier
        lock.lock()
        if markExpired {
            _isExpired = true
        }
        if !_ended, _taskID != .invalid {
            idToEnd = _taskID
            _taskID = .invalid
            _ended = true
        } else {
            idToEnd = .invalid
            _ended = true
        }
        lock.unlock()

        guard idToEnd != .invalid else { return }
        endOnMainActor(idToEnd)
    }

    private func endOnMainActor(_ id: UIBackgroundTaskIdentifier) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                endTask(id)
            }
        } else {
            let endTask = self.endTask
            Task { @MainActor in
                endTask(id)
            }
        }
    }

    deinit {
        end()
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
