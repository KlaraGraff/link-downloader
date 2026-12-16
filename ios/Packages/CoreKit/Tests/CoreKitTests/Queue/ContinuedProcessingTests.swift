import Foundation
import XCTest
@testable import CoreKit

final class ContinuedProcessingTests: XCTestCase {

    // MARK: - HostServicesImpl Synchronous 1 Hz Download Progress Throttling

    func testHostServicesThrottlesDownloadProgressObserverAndFlushesOnCompletion() async throws {
        let progressStore = LiveProgressStore()
        let host = HostServicesImpl(
            keychainStore: KeychainStore(inMemoryKeyData: nil),
            progressStore: progressStore
        )
        let recorder = DownloadObserverRecorder()
        host.setDownloadProgressObserver(minInterval: .milliseconds(120)) { taskID, done, total in
            recorder.record(taskID: taskID, completedBytes: done, totalBytes: total)
        }

        let callback = host.makePyHostCallback()
        let sendProgress: (String, Int64, Int64) -> Void = { taskID, done, total in
            let payload = "{\"task_id\":\"\(taskID)\",\"done\":\(done),\"total\":\(total),\"speed\":1024,\"stage\":\"downloading\"}"
            let resp = callback(HostCallbackKind.progressDownload, payload)
            XCTAssertEqual(resp, "{\"ok\":true}")
        }

        // First callback passes immediately; rapid burst within the throttle window is dropped synchronously.
        sendProgress("vid-1", 100, 1_000)
        for step in 2...50 {
            sendProgress("vid-1", Int64(step * 10), 1_000)
        }
        // A different taskID has an independent throttle slot and passes immediately.
        sendProgress("vid-2", 50, 500)

        let afterBurst = recorder.snapshot()
        XCTAssertEqual(afterBurst.count, 2, "Burst within minInterval must only emit first event per taskID")
        XCTAssertEqual(afterBurst[0], .init(taskID: "vid-1", completedBytes: 100, totalBytes: 1_000))
        XCTAssertEqual(afterBurst[1], .init(taskID: "vid-2", completedBytes: 50, totalBytes: 500))
        XCTAssertEqual(host.downloadProgressThrottleEntryCount, 2)

        // ProgressStore itself still receives the latest unthrottled value via LiveProgressStore.updateSync.
        let liveSnapshot = await progressStore.snapshot()
        XCTAssertEqual(liveSnapshot[LiveProgressStore.videoKey(for: "vid-1")]?.downloadedBytes, 500)

        // After the throttle window elapses, the next callback passes through.
        try await Task.sleep(for: .milliseconds(150))
        sendProgress("vid-1", 750, 1_000)
        let afterWindow = recorder.snapshot()
        XCTAssertEqual(afterWindow.count, 3)
        XCTAssertEqual(afterWindow[2], .init(taskID: "vid-1", completedBytes: 750, totalBytes: 1_000))

        // Completion (`fraction >= 1.0`) bypasses the throttle window immediately and cleans up tracking state.
        sendProgress("vid-1", 1_000, 1_000)
        let afterComplete = recorder.snapshot()
        XCTAssertEqual(afterComplete.count, 4)
        XCTAssertEqual(afterComplete[3], .init(taskID: "vid-1", completedBytes: 1_000, totalBytes: 1_000))
        XCTAssertEqual(host.downloadProgressThrottleEntryCount, 1, "Completed taskID must be removed from throttle dictionary")

        // Clearing the observer removes remaining tracking state and suppresses further callbacks.
        host.setDownloadProgressObserver(nil)
        XCTAssertEqual(host.downloadProgressThrottleEntryCount, 0)
        sendProgress("vid-2", 500, 500)
        XCTAssertEqual(recorder.snapshot().count, 4)
    }

    // MARK: - LiveBackgroundTransfer External Expiration Handler & Pan Identifier Round-Trip

    func testLiveBackgroundTransferSanitizesAndResolvesPanContinuedIdentifier() async {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-ContinuedID-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let registeredIDs = LockedArray<String>()
        let submitted = LockedArray<String>()

        let transfer = LiveBackgroundTransfer(
            store: FakeDownloadStore(),
            pythonRuntime: SpyPythonRuntime(),
            progressStore: LiveProgressStore(),
            netGuard: FakeNetGuard(),
            notifier: NoopNotifier(),
            paths: .temporary(root: tempRoot),
            continuedIdentifierPrefix: "com.example.custom.download",
            continuedTaskRegistrar: { identifier in
                registeredIDs.append(identifier)
                return true
            },
            continuedTaskSubmitter: { identifier, _, _ in
                submitted.append(identifier)
            }
        )

        let rawPanTaskID = "pan:baidu-task-42"
        await transfer.beginContinuedProcessing(taskID: rawPanTaskID, title: "网盘压缩包.zip")

        let expectedIdentifier = "com.example.custom.download.pan_baidu-task-42"
        XCTAssertEqual(registeredIDs.snapshot(), [expectedIdentifier])
        XCTAssertEqual(submitted.snapshot(), [expectedIdentifier])
        XCTAssertEqual(
            transfer.resolveTaskID(forContinuedIdentifier: expectedIdentifier),
            rawPanTaskID,
            "Sanitized BGContinuedProcessingTask identifier must map back to exact original 'pan:' taskID"
        )

        await transfer.endContinuedProcessing(taskID: rawPanTaskID, success: true)
    }

    func testLiveBackgroundTransferExternalExpirationHandlerSkipsPythonAndTier3VideoPause() async {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-ExternalExpiry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let pythonSpy = SpyPythonRuntime()
        let notifierSpy = SpyNotifier()
        let transfer = LiveBackgroundTransfer(
            store: FakeDownloadStore(),
            pythonRuntime: pythonSpy,
            progressStore: LiveProgressStore(),
            netGuard: FakeNetGuard(),
            notifier: notifierSpy,
            paths: .temporary(root: tempRoot)
        )

        let videoPauseCalls = LockedArray<String>()
        let suspendCalls = LockedArray<String>()
        let panExpiryCalls = LockedArray<String>()

        transfer.setTier3PauseHandler { taskID in
            videoPauseCalls.append(taskID)
        }
        transfer.setHandoffSuspendHandler { taskID in
            suspendCalls.append(taskID)
            return true
        }
        transfer.setExternalContinuedExpirationHandler(prefix: "pan:") { taskID in
            panExpiryCalls.append(taskID)
        }

        // Expiring a `"pan:"` task must invoke only the registered external handler and never touch Python or video pause.
        await transfer.handleContinuedTaskExpiration(taskID: "pan:file-99")

        XCTAssertEqual(panExpiryCalls.snapshot(), ["pan:file-99"])
        XCTAssertTrue(videoPauseCalls.snapshot().isEmpty, "Pan expiration must not call video Tier 3 pause handler")
        XCTAssertTrue(suspendCalls.snapshot().isEmpty, "Pan expiration must not call video handoff suspend handler")
        let pythonFunctionsAfterPan = await pythonSpy.calledFunctions
        let pythonCancelledAfterPan = await pythonSpy.cancelledTaskIDs
        XCTAssertTrue(pythonFunctionsAfterPan.isEmpty, "Pan expiration must never invoke pythonRuntime.call")
        XCTAssertTrue(pythonCancelledAfterPan.isEmpty, "Pan expiration must never invoke pythonRuntime.cancelTask")
        let defaultNotifierCallsAfterPan = await notifierSpy.backgroundPausedCounts
        XCTAssertTrue(defaultNotifierCallsAfterPan.isEmpty, "External handler owns its own notification delivery")

        // Expiring a regular video task (non-matching prefix) still escalates through Python -> Tier 3 fallback.
        await transfer.handleContinuedTaskExpiration(taskID: "video-task-7")

        let pythonFunctionsAfterVideo = await pythonSpy.calledFunctions
        let pythonCancelledAfterVideo = await pythonSpy.cancelledTaskIDs
        XCTAssertEqual(suspendCalls.snapshot(), ["video-task-7"])
        XCTAssertEqual(pythonCancelledAfterVideo, ["video-task-7"])
        XCTAssertEqual(pythonFunctionsAfterVideo, [PythonBridgeFunction.handoffExport])
        XCTAssertEqual(videoPauseCalls.snapshot(), ["video-task-7"])
        let defaultNotifierCallsAfterVideo = await notifierSpy.backgroundPausedCounts
        XCTAssertEqual(defaultNotifierCallsAfterVideo, [1])
    }
}

// MARK: - Test Helpers

private struct RecordedDownloadProgress: Equatable, Sendable {
    let taskID: String
    let completedBytes: Int64
    let totalBytes: Int64
}

private final class DownloadObserverRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [RecordedDownloadProgress] = []

    func record(taskID: String, completedBytes: Int64, totalBytes: Int64) {
        lock.lock()
        entries.append(RecordedDownloadProgress(taskID: taskID, completedBytes: completedBytes, totalBytes: totalBytes))
        lock.unlock()
    }

    func snapshot() -> [RecordedDownloadProgress] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        items.append(element)
        lock.unlock()
    }

    func snapshot() -> [Element] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private actor SpyPythonRuntime: PythonRuntime {
    private(set) var calledFunctions: [String] = []
    private(set) var cancelledTaskIDs: [String] = []

    func start() async throws {}

    func preload() async throws -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 0, preloadDurationMs: 0, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        calledFunctions.append(function)
        // Return unsupported handoff so video expiration escalates deterministically to Tier 3.
        return "{\"ok\":true,\"data\":{\"task_id\":\"video-task-7\",\"supports_background_handoff\":false,\"streams\":[]}}"
    }

    func cancelTask(taskID: String) async {
        cancelledTaskIDs.append(taskID)
    }

    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 0, preloadDurationMs: 0, isReady: true)
    }
}

private actor SpyNotifier: NotificationDelivering {
    private(set) var backgroundPausedCounts: [Int] = []

    func requestAuthorizationIfNeeded() async {}
    func notifyDownloadCompleted(taskID: String, title: String, tag: String, savedWhere: String) async {}
    func notifyDownloadFailed(taskID: String, title: String, error: String) async {}
    func notifyBackgroundPaused(pausedCount: Int) async {
        backgroundPausedCounts.append(pausedCount)
    }
    func notifyMeteredPaused(pausedCount: Int, remainingBytes: Int64) async {}
    func cancelMeteredNotification() async {}
}
