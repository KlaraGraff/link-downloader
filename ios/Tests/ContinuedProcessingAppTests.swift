@testable import CoreKit
import Foundation
import MediaKit
import PanKit
import UIKit
import XCTest
@testable import LinkDownloader

@MainActor
final class ContinuedProcessingAppTests: XCTestCase {

    func testPanLaunchReconcilesSavedPausesOnceNetworkPermits() async throws {
        let pan = FakePanEngine(initialTasks: [PanTaskStatus.paused, .running, .failed].enumerated().map {
            PanTask(id: String($0.offset), provider: .baidu, name: "job", status: $0.element, downloadedBytes: 0, totalBytes: 1)
        })
        _ = try await pan.pauseForSystem()
        let network = FakeNetGuard(policy: .wifiOnly, state: .cellular)
        let env = makeEnvironment(
            panEngine: pan,
            backgroundTransfer: ContinuedTestBackgroundTransfer(activeContinuedTaskIDs: []),
            network: network
        )
        await env.reconcilePanAfterLaunch()
        let held = try await pan.listTasks()
        XCTAssertEqual(held.map(\.status), [.paused, .paused, .failed])
        await network.setState(.wifi)
        await env.handleNetworkStateChange(.wifi)
        let released = try await pan.listTasks()
        XCTAssertEqual(released.map(\.status), [.paused, .running, .failed])
    }

    func testPanSystemResumeRequiresForegroundAndPermittedNetwork() async throws {
        for wifiFirst in [true, false] {
            let pan = FakePanEngine(initialTasks: [PanTaskStatus.running, .failed, .queued].enumerated().map {
                PanTask(id: String($0.offset), provider: .baidu, name: "job", status: $0.element, downloadedBytes: 0, totalBytes: 1)
            })
            try await pan.pause(taskID: "0")
            let network = FakeNetGuard(policy: .wifiOnly, state: .wifi)
            let env = makeEnvironment(
                panEngine: pan,
                backgroundTransfer: ContinuedTestBackgroundTransfer(activeContinuedTaskIDs: []),
                network: network
            )
            if wifiFirst {
                await network.setState(.cellular)
                await env.handleNetworkStateChange(.cellular)
                env.handleDidEnterBackground()
                await network.setState(.wifi)
                await env.handleNetworkStateChange(.wifi)
            } else {
                env.handleDidEnterBackground()
                await env.handlePanContinuedProcessingExpired(taskID: "pan:2")
                await network.setState(.cellular)
                await env.handleNetworkStateChange(.cellular)
                env.handleDidBecomeActive()
            }
            try await Task.sleep(for: .milliseconds(100))
            let held = try await pan.listTasks()
            XCTAssertEqual(held.map(\.status), [.paused, .failed, .paused])
            if wifiFirst {
                env.handleDidBecomeActive()
            } else {
                await network.setState(.wifi)
                await env.handleNetworkStateChange(.wifi)
            }
            try await Task.sleep(for: .milliseconds(100))
            let released = try await pan.listTasks()
            XCTAssertEqual(released.map(\.status), [.paused, .failed, .running])
        }
    }

    // MARK: - Pan Tier 1 Active: No Premature Pause in Background

    func testDidEnterBackgroundSkipsPanPauseWhenTier1ContinuedProcessingIsActive() async throws {
        let activePan = PanTask(
            id: "pan-active-1",
            provider: .baidu,
            name: "大文件素材.zip",
            status: .running,
            downloadedBytes: 25_000_000,
            totalBytes: 100_000_000
        )
        let pan = ContinuedTestPanEngine(tasks: [activePan])
        let transfer = ContinuedTestBackgroundTransfer(activeContinuedTaskIDs: [LiveProgressStore.panKey(for: activePan.id)])
        let notifier = ContinuedTestNotifier()
        let env = makeEnvironment(panEngine: pan, backgroundTransfer: transfer, notifier: notifier)

        env.handleDidEnterBackground()
        try await Task.sleep(nanoseconds: 100_000_000)

        let pauseCount = await pan.pauseAllCallCount
        let resumeCount = await pan.resumeAllCallCount
        let notifiedCounts = await notifier.backgroundPausedCounts
        XCTAssertEqual(pauseCount, 0, "Pan tasks hosted by active Tier 1 must not be paused on didEnterBackground")
        XCTAssertEqual(resumeCount, 0)
        XCTAssertTrue(notifiedCounts.isEmpty)

        // Returning to foreground when pan was never paused must not issue a spurious resumeAll().
        env.handleDidBecomeActive()
        try await Task.sleep(nanoseconds: 80_000_000)
        let resumeAfterForeground = await pan.resumeAllCallCount
        XCTAssertEqual(resumeAfterForeground, 0)
    }

    // MARK: - Pan Tier 1 Inactive: Fallback Pause + Notify + Auto-Resume on Foreground

    func testDidEnterBackgroundPausesPanAndNotifiesWhenTier1InactiveThenResumesOnForeground() async throws {
        let activePan = PanTask(
            id: "pan-fallback-1",
            provider: .quark,
            name: "归档视频.mkv",
            status: .running,
            downloadedBytes: 10_000_000,
            totalBytes: 200_000_000
        )
        let pan = ContinuedTestPanEngine(tasks: [activePan])
        let transfer = ContinuedTestBackgroundTransfer(activeContinuedTaskIDs: [])
        let notifier = ContinuedTestNotifier()
        let env = makeEnvironment(panEngine: pan, backgroundTransfer: transfer, notifier: notifier)

        env.handleDidEnterBackground()
        try await Task.sleep(nanoseconds: 100_000_000)

        let pauseCount = await pan.pauseAllCallCount
        let notifiedCounts = await notifier.backgroundPausedCounts
        let tasksAfterBg = try await pan.listTasks()
        XCTAssertEqual(pauseCount, 1, "Unprotected active pan tasks must fall back to pan.pauseAll()")
        XCTAssertEqual(tasksAfterBg.first?.status, .paused)
        XCTAssertEqual(notifiedCounts, [1], "Fallback pause must trigger background paused notification")

        // Returning to foreground automatically resumes pan tasks paused for background.
        env.handleDidBecomeActive()
        try await Task.sleep(nanoseconds: 100_000_000)

        let resumeCount = await pan.resumeAllCallCount
        let tasksAfterFg = try await pan.listTasks()
        XCTAssertEqual(resumeCount, 1)
        XCTAssertEqual(tasksAfterFg.first?.status, .running)
    }

    // MARK: - Pan Tier 1 Expiration via LiveBackgroundTransfer: Graceful Pause + Notify + Auto-Resume

    func testPanTier1ExpirationViaLiveBackgroundTransferPausesNotifiesSkipsPythonAndAutoResumes() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-continued-expiry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let activePan = PanTask(
            id: "pan-expiring-1",
            provider: .baidu,
            name: "4K原片.mp4",
            status: .running,
            downloadedBytes: 40_000_000,
            totalBytes: 500_000_000
        )
        let pan = ContinuedTestPanEngine(tasks: [activePan])
        let pythonSpy = ContinuedTestPythonRuntime()
        let notifier = ContinuedTestNotifier()
        let liveTransfer = LiveBackgroundTransfer(
            store: FakeDownloadStore(),
            pythonRuntime: pythonSpy,
            progressStore: LiveProgressStore(),
            netGuard: FakeNetGuard(),
            notifier: notifier,
            paths: .temporary(root: tempRoot)
        )

        let env = makeEnvironment(
            paths: .temporary(root: tempRoot),
            pythonRuntime: pythonSpy,
            panEngine: pan,
            backgroundTransfer: liveTransfer,
            notifier: notifier
        )

        // Trigger the exact production external expiration handler wired on `LiveBackgroundTransfer` for `"pan:"`.
        await liveTransfer.handleContinuedTaskExpiration(taskID: LiveProgressStore.panKey(for: activePan.id))

        let pauseCount = await pan.pauseAllCallCount
        let notifiedCounts = await notifier.backgroundPausedCounts
        let pythonCalls = await pythonSpy.calledFunctions
        XCTAssertEqual(pauseCount, 1, "Pan Tier 1 expiration must call pan.pauseAll()")
        XCTAssertEqual(notifiedCounts, [1], "Pan Tier 1 expiration must notify user")
        XCTAssertTrue(pythonCalls.isEmpty, "Pan Tier 1 expiration must never call Python handoff")

        // Returning to foreground auto-resumes pan downloads that were paused by Tier 1 expiration.
        env.handleDidBecomeActive()
        try await Task.sleep(nanoseconds: 100_000_000)
        let resumeCount = await pan.resumeAllCallCount
        XCTAssertEqual(resumeCount, 1)
    }

    // MARK: - PanEventRelay Lifecycle + 1 Hz Progress Forwarding + HostServices Video Observer

    func testPanEventRelayDrivesContinuedProcessingLifecycleAndThrottledProgress() async throws {
        let pan = ContinuedTestPanEngine(tasks: [])
        let transfer = ContinuedTestBackgroundTransfer(activeContinuedTaskIDs: [])
        let hostServices = HostServicesImpl(
            keychainStore: KeychainStore.inMemory(),
            progressStore: LiveProgressStore()
        )
        let env = makeEnvironment(
            panEngine: pan,
            backgroundTransfer: transfer,
            hostServices: hostServices,
            panContinuedProgressMinInterval: .milliseconds(120)
        )

        env.startBackgroundEventObservers()
        try await Task.sleep(nanoseconds: 50_000_000)

        let runningTask = PanTask(
            id: "p1",
            provider: .baidu,
            name: "课程合集.zip",
            status: .running,
            downloadedBytes: 0,
            totalBytes: 1_000
        )
        await pan.emit(.tasksUpdated(updated: [runningTask], removedIDs: []))
        try await Task.sleep(nanoseconds: 80_000_000)

        let began = await transfer.beganTasks
        XCTAssertEqual(began.map(\.taskID), ["pan:p1"])
        XCTAssertEqual(began.map(\.title), ["课程合集.zip"])

        // Rapid burst of progress updates should be throttled to 1 forwarded call within the window.
        for step in 1...10 {
            await pan.emit(.progress(
                totalSpeedBytesPerSecond: 1024,
                items: [
                    PanProgressUpdate(
                        taskID: "p1",
                        downloadedBytes: Int64(step * 50),
                        totalBytes: 1_000,
                        speedBytesPerSecond: 1024,
                        phase: "下载中"
                    )
                ]
            ))
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        let updatesAfterBurst = await transfer.progressUpdates
        XCTAssertEqual(updatesAfterBurst.count, 1)
        XCTAssertEqual(updatesAfterBurst.first?.taskID, "pan:p1")

        // After the throttle window, a new progress update is forwarded, and completion bypasses throttling.
        try await Task.sleep(for: .milliseconds(140))
        await pan.emit(.progress(
            totalSpeedBytesPerSecond: 1024,
            items: [PanProgressUpdate(taskID: "p1", downloadedBytes: 800, totalBytes: 1_000, speedBytesPerSecond: 1024)]
        ))
        await pan.emit(.progress(
            totalSpeedBytesPerSecond: 0,
            items: [PanProgressUpdate(taskID: "p1", downloadedBytes: 1_000, totalBytes: 1_000, speedBytesPerSecond: 0)]
        ))
        try await Task.sleep(nanoseconds: 80_000_000)
        let updatesAfterCompletion = await transfer.progressUpdates
        XCTAssertEqual(updatesAfterCompletion.count, 3)
        XCTAssertEqual(updatesAfterCompletion.last?.completedBytes, 1_000)

        // Task completion ends BGContinuedProcessingTask with success = true.
        let doneTask = PanTask(
            id: "p1",
            provider: .baidu,
            name: "课程合集.zip",
            status: .completed,
            downloadedBytes: 1_000,
            totalBytes: 1_000
        )
        await pan.emit(.tasksUpdated(updated: [doneTask], removedIDs: []))
        try await Task.sleep(nanoseconds: 80_000_000)
        let ended = await transfer.endedTasks
        XCTAssertEqual(ended.map(\.taskID), ["pan:p1"])
        XCTAssertEqual(ended.map(\.success), [true])

        // HostServicesImpl wired by AppEnvironment forwards video progress.download to backgroundTransfer.
        let pyCallback = hostServices.makePyHostCallback()
        _ = pyCallback(
            HostCallbackKind.progressDownload,
            "{\"task_id\":\"vid-99\",\"done\":250,\"total\":1000,\"speed\":500,\"stage\":\"downloading\"}"
        )
        try await Task.sleep(nanoseconds: 80_000_000)
        let allUpdates = await transfer.progressUpdates
        XCTAssertTrue(
            allUpdates.contains { $0.taskID == "vid-99" && $0.completedBytes == 250 && $0.totalBytes == 1_000 },
            "HostServicesImpl download observer must forward video progress to backgroundTransfer.updateContinuedProgress"
        )
    }

    // MARK: - Info.plist

    func testBuiltAppDeclaresExemptEncryption() throws {
        let value = try XCTUnwrap(Bundle.main.infoDictionary?["ITSAppUsesNonExemptEncryption"] as? NSNumber)
        XCTAssertEqual(CFGetTypeID(value), CFBooleanGetTypeID())
        XCTAssertFalse(value.boolValue)
    }

    func testInfoPlistRetainsContinuedProcessingWildcardAndDropsDeadProcessingIdentifier() throws {
        let infoPlistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // ios
            .appendingPathComponent("LinkDownloader/Resources/Info.plist")

        let data = try Data(contentsOf: infoPlistURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )
        let permitted = try XCTUnwrap(plist["BGTaskSchedulerPermittedIdentifiers"] as? [String])
        XCTAssertTrue(
            permitted.contains("$(APP_BUNDLE_IDENTIFIER).download.*"),
            "Info.plist must retain $(APP_BUNDLE_IDENTIFIER).download.* for iOS 26 BGContinuedProcessingTask"
        )
        XCTAssertFalse(
            permitted.contains("$(APP_BUNDLE_IDENTIFIER).processing"),
            "Dead BGProcessingTask identifier $(APP_BUNDLE_IDENTIFIER).processing must be removed"
        )

        let bgModes = try XCTUnwrap(plist["UIBackgroundModes"] as? [String])
        XCTAssertTrue(bgModes.contains("fetch"))
        XCTAssertTrue(bgModes.contains("processing"), "UIBackgroundModes must keep 'processing' for BGContinuedProcessingTask")
    }

    // MARK: - Factory

    private func makeEnvironment(
        paths: StoragePaths = .temporary(root: FileManager.default.temporaryDirectory.appendingPathComponent("ld-continued-test", isDirectory: true)),
        pythonRuntime: any PythonRuntime = FakePythonRuntime(),
        panEngine: any PanEngine,
        backgroundTransfer: any BackgroundTransfer,
        network: any NetGuard = FakeNetGuard(),
        notifier: any NotificationDelivering = NoopNotifier(),
        hostServices: any HostServices = FakeHostServices(),
        panContinuedProgressMinInterval: Duration = .seconds(1)
    ) -> AppEnvironment {
        let core = CoreServices(
            paths: paths,
            pythonRuntime: pythonRuntime,
            parseService: FakeParseService(),
            downloadQueue: FakeDownloadQueue(),
            progressStore: LiveProgressStore(),
            backgroundTransfer: backgroundTransfer,
            netGuard: network,
            library: FakeLibrary(),
            hostServices: hostServices
        )
        return AppEnvironment(
            core: core,
            panEngine: panEngine,
            media: .preview,
            initiallyReady: true,
            notifier: notifier,
            suppressOnboarding: true,
            panContinuedProgressMinInterval: panContinuedProgressMinInterval,
            beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 505) },
            endBackgroundTask: { _ in }
        )
    }
}

// MARK: - Test Doubles

private actor ContinuedTestBackgroundTransfer: BackgroundTransfer {
    struct BeginCall: Equatable, Sendable {
        let taskID: String
        let title: String
    }

    struct ProgressCall: Equatable, Sendable {
        let taskID: String
        let completedBytes: Int64
        let totalBytes: Int64
    }

    struct EndCall: Equatable, Sendable {
        let taskID: String
        let success: Bool
    }

    private var activeContinuedTaskIDs: Set<String>
    private(set) var beganTasks: [BeginCall] = []
    private(set) var progressUpdates: [ProgressCall] = []
    private(set) var endedTasks: [EndCall] = []

    init(activeContinuedTaskIDs: Set<String>) {
        self.activeContinuedTaskIDs = activeContinuedTaskIDs
    }

    func beginContinuedProcessing(taskID: String, title: String) async {
        beganTasks.append(BeginCall(taskID: taskID, title: title))
    }

    func updateContinuedProgress(taskID: String, completedBytes: Int64, totalBytes: Int64) async {
        progressUpdates.append(ProgressCall(taskID: taskID, completedBytes: completedBytes, totalBytes: totalBytes))
    }

    func endContinuedProcessing(taskID: String, success: Bool) async {
        activeContinuedTaskIDs.remove(taskID)
        endedTasks.append(EndCall(taskID: taskID, success: success))
    }

    func prepareHandoff(taskID: String) async throws -> [BackgroundChunkRange] { [] }
    func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) async {
        completionHandler()
    }
    func reconcilePendingChunks() async throws -> Int { 0 }
    func reconcilePendingChunks(forTaskID taskID: String) async throws -> Int { 0 }

    func isContinuedProcessingActive(for taskID: String) async -> Bool {
        activeContinuedTaskIDs.contains(taskID)
    }
}

private actor ContinuedTestNotifier: NotificationDelivering {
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

private actor ContinuedTestPythonRuntime: PythonRuntime {
    private(set) var calledFunctions: [String] = []

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 0, preloadDurationMs: 0, isReady: true)
    }
    func call(function: String, argsJSON: String) async throws -> String {
        calledFunctions.append(function)
        return "{\"ok\":true,\"data\":{}}"
    }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 0, preloadDurationMs: 0, isReady: true)
    }
}

private actor ContinuedTestPanEngine: PanEngine {
    private var tasks: [PanTask]
    private var continuations: [UUID: AsyncStream<PanEngineEvent>.Continuation] = [:]
    private(set) var pauseAllCallCount = 0
    private(set) var resumeAllCallCount = 0

    init(tasks: [PanTask]) {
        self.tasks = tasks
    }

    func start() async throws {}
    func stop() async {}
    func ping() async throws -> String { "pong" }
    func cancelRequest(_ requestID: Int64) async {}
    func detect(text: String) async -> PanDetectResult? { nil }
    func detectAll(text: String) async -> [PanLink] { [] }
    func openShare(link: PanLink, password: String?) async throws -> PanOpenShareResult {
        PanOpenShareResult(sessionID: "", provider: link.provider, title: link.url, entries: [])
    }
    func listShare(url: String, code: String?) async throws -> [PanShareEntry] { [] }
    func listDir(sessionID: String, dirID: String) async throws -> [PanShareEntry] { [] }
    func listTree(sessionID: String, ids: [String]) async throws -> [String: [PanShareEntry]] { [:] }
    func addShareTasks(sessionID: String, entries: [PanShareEntry], saveDir: String) async throws -> PanAddTasksResult {
        PanAddTasksResult()
    }
    func closeShare(sessionID: String) async {}
    func downloadNote(sessionID: String) async throws -> String { "" }
    func stageNote(sessionID: String, sizes: [Int64], folders: Int) async throws -> PanStageNote { PanStageNote() }
    func accounts() async throws -> [PanAccount] { [] }
    func startQRLogin(provider: PanProvider) async throws -> PanQRLogin {
        PanQRLogin(id: "qr", imageDataURI: "", hint: "")
    }
    func pollQRLogin(provider: PanProvider, qrID: String) async throws -> PanQRPollResult {
        PanQRPollResult(status: .waiting)
    }
    func loginWithToken(provider: PanProvider, token: String) async throws -> PanAccount {
        PanAccount(provider: provider)
    }
    func refreshAccount(provider: PanProvider, force: Bool) async throws -> PanAccount {
        PanAccount(provider: provider)
    }
    func logout(provider: PanProvider) async throws {}
    func pendingCaptchas() async throws -> [PanCaptchaChallenge] { [] }
    func submitCaptcha(id: String, code: String) async throws {}
    func cancelCaptcha(id: String) async throws {}
    func refreshCaptcha(id: String) async throws {}

    func listTasks() async throws -> [PanTask] { tasks }
    func pause(taskID: String) async throws {}
    func resume(taskID: String) async throws {}
    func pauseMany(taskIDs: [String]) async throws {}
    func resumeMany(taskIDs: [String]) async throws {}
    func removeMany(taskIDs: [String], deleteFile: Bool) async throws {}

    private var systemPaused = Set<String>()
    func pauseForSystem() async throws -> [String] {
        let ids = tasks.filter(\.isActive).map(\.id)
        systemPaused.formUnion(ids)
        try await pauseAll()
        return ids
    }

    func resumeSystemPaused() async throws {
        let original = tasks
        try await resumeAll()
        tasks = zip(original, tasks).map { systemPaused.contains($0.0.id) ? $0.1 : $0.0 }
        systemPaused.removeAll()
    }

    func pauseAll() async throws {
        pauseAllCallCount += 1
        tasks = tasks.map { task in
            guard task.isActive else { return task }
            return PanTask(
                id: task.id,
                provider: task.provider,
                name: task.name,
                status: .paused,
                downloadedBytes: task.downloadedBytes,
                totalBytes: task.totalBytes
            )
        }
    }

    func resumeAll() async throws {
        resumeAllCallCount += 1
        tasks = tasks.map { task in
            guard task.status == .paused else { return task }
            return PanTask(
                id: task.id,
                provider: task.provider,
                name: task.name,
                status: .running,
                downloadedBytes: task.downloadedBytes,
                totalBytes: task.totalBytes
            )
        }
    }

    func clearCompleted() async throws {}
    func retryFailed() async throws -> Int { 0 }
    func getSettings() async throws -> PanEngineSettings { PanEngineSettings() }
    func saveSettings(_ settings: PanEngineSettings) async throws -> PanEngineSettings { settings }

    func tgStatus() async throws -> TelegramStatus { TelegramStatus() }
    func tgConfig(proxy: String) async throws {}
    func tgSetAPI(apiID: Int, apiHash: String) async throws -> TelegramStatus { TelegramStatus() }
    func tgDetect(text: String) async -> [TelegramLink] { [] }
    func tgLoginQR() async throws -> TelegramLoginState { TelegramLoginState(stage: "qr") }
    func tgLoginState() async throws -> TelegramLoginState { TelegramLoginState(stage: "idle") }
    func tgSendCode(phone: String) async throws -> TelegramLoginState { TelegramLoginState(stage: "code") }
    func tgResendCode() async throws -> TelegramLoginState { TelegramLoginState(stage: "code") }
    func tgSignIn(code: String) async throws -> TelegramStatus { TelegramStatus() }
    func tgPassword(_ password: String) async throws -> TelegramStatus { TelegramStatus() }
    func tgCancelLogin() async {}
    func tgLogout() async throws {}
    func tgDialogs() async throws -> [TelegramDialog] { [] }
    func tgOpen(url: String) async throws -> TelegramOpenResult {
        TelegramOpenResult(sessionID: "", url: url, title: "")
    }
    func tgScan(sessionID: String, kind: TelegramMediaKind, limit: Int) async throws -> TelegramScanResult {
        TelegramScanResult(items: [], loaded: 0, total: 0, done: true)
    }
    func tgThumbs(sessionID: String, ids: [String]) async throws -> [String: String] { [:] }
    func tgDownload(sessionID: String, ids: [String], saveDir: String) async throws -> PanAddTasksResult {
        PanAddTasksResult()
    }
    func tgClose(sessionID: String) async {}

    func emit(_ event: PanEngineEvent) {
        for cont in continuations.values {
            cont.yield(event)
        }
    }

    func events() async -> AsyncStream<PanEngineEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }
}
