import CoreKit
import Foundation
import MediaKit
import PanKit
import UIKit
import XCTest
@testable import LinkDownloader

/// Controllable `PanEngine` test double for Parity Group B tests (#27 global captcha & #42 metered guard).
private actor GroupBTestPanEngine: PanEngine {
    private var continuations: [UUID: AsyncStream<PanEngineEvent>.Continuation] = [:]
    var pendingCaptchaList: [PanCaptchaChallenge] = []
    var submittedCaptchas: [(id: String, code: String)] = []
    var refreshedCaptchaIDs: [String] = []
    var cancelledCaptchaIDs: [String] = []
    var tasks: [PanTask] = []
    var pauseAllCallCount = 0
    var resumeAllCallCount = 0

    init(tasks: [PanTask] = []) {
        self.tasks = tasks
    }

    func start() async throws {}
    func stop() async {}
    func ping() async throws -> String { "group-b" }
    func cancelRequest(_ requestID: Int64) async {}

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

    func emit(_ event: PanEngineEvent) {
        for cont in continuations.values {
            cont.yield(event)
        }
    }

    func setPendingCaptchas(_ list: [PanCaptchaChallenge]) {
        pendingCaptchaList = list
    }

    func detect(text: String) async -> PanDetectResult? { nil }
    func detectAll(text: String) async -> [PanLink] { [] }
    func openShare(link: PanLink, password: String?) async throws -> PanOpenShareResult {
        PanOpenShareResult(sessionID: "", provider: link.provider, title: link.url, entries: [])
    }
    func listShare(url: String, code: String?) async throws -> [PanShareEntry] { [] }
    func listDir(sessionID: String, dirID: String) async throws -> [PanShareEntry] { [] }
    func listTree(sessionID: String, ids: [String]) async throws -> [PanShareEntry] { [] }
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

    func pendingCaptchas() async throws -> [PanCaptchaChallenge] { pendingCaptchaList }

    func submitCaptcha(id: String, code: String) async throws {
        submittedCaptchas.append((id, code))
        pendingCaptchaList.removeAll { $0.id == id }
    }

    func cancelCaptcha(id: String) async throws {
        cancelledCaptchaIDs.append(id)
        pendingCaptchaList.removeAll { $0.id == id }
    }

    func refreshCaptcha(id: String) async throws {
        refreshedCaptchaIDs.append(id)
        if let idx = pendingCaptchaList.firstIndex(where: { $0.id == id }) {
            let old = pendingCaptchaList[idx]
            pendingCaptchaList[idx] = PanCaptchaChallenge(
                id: old.id,
                provider: old.provider,
                imageDataURI: "data:image/png;base64,refreshed",
                prompt: old.prompt
            )
        }
    }

    func listTasks() async throws -> [PanTask] { tasks }
    func pause(taskID: String) async throws {}
    func resume(taskID: String) async throws {}
    func pauseMany(taskIDs: [String]) async throws {}
    func resumeMany(taskIDs: [String]) async throws {}
    func removeMany(taskIDs: [String], deleteFile: Bool) async throws {}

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
}

@MainActor
final class ParityGroupBTests: XCTestCase {

    // MARK: - #27 Global Baidu Captcha Sheet

    func testGlobalCaptchaLifecycleViaAppEnvironmentAndEventRelay() async throws {
        let pan = GroupBTestPanEngine()
        let challenge1 = PanCaptchaChallenge(
            id: "baidu-cap-1",
            provider: .baidu,
            imageDataURI: "data:image/png;base64,initial",
            prompt: "请输入百度网盘验证码"
        )
        let challenge2 = PanCaptchaChallenge(
            id: "baidu-cap-2",
            provider: .baidu,
            imageDataURI: "data:image/png;base64,second",
            prompt: "请再次输入验证码"
        )

        let (captchaSuite, captchaDefaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "captcha")
        defer { captchaDefaults.removePersistentDomain(forName: captchaSuite) }

        let env = AppEnvironment(
            core: .emptyPreview,
            panEngine: pan,
            media: .preview,
            initiallyReady: true,
            onboardingDefaults: captchaDefaults,
            suppressOnboarding: true
        )

        let captchaAskedExpectation = expectation(description: "PanEngineSeam relays .captchaAsked")
        let relay = PanEngineSeam.startEventRelay(
            panEngine: pan,
            progressStore: env.core.progressStore,
            onTasksChanged: { _ in },
            onCaptchaAsked: {
                Task { @MainActor in
                    await env.checkPendingCaptchas()
                    captchaAskedExpectation.fulfill()
                }
            }
        )
        defer { relay.cancel() }

        // Give the relay task a brief turn to subscribe to events().
        try? await Task.sleep(nanoseconds: 50_000_000)

        await pan.setPendingCaptchas([challenge1, challenge2])
        await pan.emit(.captchaAsked)
        await fulfillment(of: [captchaAskedExpectation], timeout: 2.0)

        XCTAssertEqual(env.activeCaptcha?.id, "baidu-cap-1")

        // Refresh updates imageDataURI for the active challenge.
        try await env.refreshCaptcha()
        XCTAssertEqual(env.activeCaptcha?.imageDataURI, "data:image/png;base64,refreshed")
        let refreshed = await pan.refreshedCaptchaIDs
        XCTAssertEqual(refreshed, ["baidu-cap-1"])

        // Submit advances automatically to the next queued captcha.
        try await env.submitCaptcha(code: "  XY12 ")
        let submitted = await pan.submittedCaptchas
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(submitted.first?.id, "baidu-cap-1")
        XCTAssertEqual(submitted.first?.code, "XY12")
        XCTAssertEqual(env.activeCaptcha?.id, "baidu-cap-2")

        // Cancel clears the remaining captcha and notifies PanEngine.
        try await env.cancelCaptcha()
        XCTAssertNil(env.activeCaptcha)
        let cancelled = await pan.cancelledCaptchaIDs
        XCTAssertEqual(cancelled, ["baidu-cap-2"])
    }

    // MARK: - #42 Global Metered Network Guard

    func testGlobalMeteredNetworkGuardHandlesCellularWiFiAndAllowCellular() async throws {
        let video = DownloadTaskRecord(
            id: "v-metered",
            title: "4K 纪录片",
            platform: "B站",
            optionLabel: "4K",
            status: .running,
            downloadedBytes: 100_000_000,
            totalBytes: 600_000_000
        )
        let panTask = PanTask(
            id: "p-metered",
            provider: .baidu,
            name: "合集.zip",
            status: .running,
            downloadedBytes: 50_000_000,
            totalBytes: 250_000_000
        )

        let queue = FakeDownloadQueue(initialTasks: [video])
        let netGuard = GroupBTestNetGuard(policy: .ask, state: .wifi)
        let pan = GroupBTestPanEngine(tasks: [panTask])
        let core = makeTestCoreServices(downloadQueue: queue, netGuard: netGuard)

        let (meteredSuite, meteredDefaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "metered")
        defer { meteredDefaults.removePersistentDomain(forName: meteredSuite) }

        let env = AppEnvironment(
            core: core,
            panEngine: pan,
            media: .preview,
            initiallyReady: true,
            onboardingDefaults: meteredDefaults,
            suppressOnboarding: true
        )
        XCTAssertFalse(env.isMeteredPromptPresented)

        // Switching to cellular under .ask pauses both video & pan tasks and triggers global prompt.
        await netGuard.pushState(.cellular)
        await env.handleNetworkStateChange(.cellular)

        XCTAssertTrue(env.isMeteredPromptPresented)
        XCTAssertEqual(env.meteredPausedCount, 2)
        XCTAssertEqual(env.meteredRemainingBytes, 700_000_000)

        let pausedVideos = await queue.tasks()
        XCTAssertEqual(pausedVideos.first?.status, .paused)
        XCTAssertEqual(pausedVideos.first?.heldByNetwork, true)
        let pausedPans = try? await pan.listTasks()
        XCTAssertEqual(pausedPans?.first?.status, .paused)

        // Choosing "wait for Wi-Fi" dismisses the global prompt without resuming.
        await env.waitForWiFi()
        XCTAssertFalse(env.isMeteredPromptPresented)
        let stillPausedVideos = await queue.tasks()
        XCTAssertEqual(stillPausedVideos.first?.status, .paused)

        // Returning to Wi-Fi auto-resumes both video and metered-paused pan tasks.
        await netGuard.pushState(.wifi)
        await env.handleNetworkStateChange(.wifi)

        let resumedVideos = await queue.tasks()
        XCTAssertEqual(resumedVideos.first?.status, .running)
        let resumedPans = try? await pan.listTasks()
        XCTAssertEqual(resumedPans?.first?.status, .running)

        // Drop to cellular again, then allow cellular -> policy becomes .allow and all tasks resume.
        await netGuard.pushState(.cellular)
        await env.handleNetworkStateChange(.cellular)
        XCTAssertTrue(env.isMeteredPromptPresented)

        await env.allowCellularAndResumeAll()
        let updatedPolicy = await netGuard.policy
        XCTAssertEqual(updatedPolicy, .allow)
        XCTAssertFalse(env.isMeteredPromptPresented)
        let runningVideos = await queue.tasks()
        XCTAssertEqual(runningVideos.first?.status, .running)
        let runningPans = try? await pan.listTasks()
        XCTAssertEqual(runningPans?.first?.status, .running)
    }

    func testMeteredGuardTriggeredQueueEventPresentsPromptUnderAskAndStaysSilentUnderWifiOnly() async {
        let video = DownloadTaskRecord(
            id: "v-event",
            title: "测试视频",
            platform: "YouTube",
            optionLabel: "1080P",
            status: .paused,
            heldByNetwork: true,
            downloadedBytes: 10_000,
            totalBytes: 50_000
        )
        let queue = GroupBEventDownloadQueue(tasks: [video])
        let netGuard = GroupBTestNetGuard(policy: .ask, state: .cellular)
        let core = makeTestCoreServices(downloadQueue: queue, netGuard: netGuard)
        let env = AppEnvironment(core: core, panEngine: GroupBTestPanEngine(), media: .preview, initiallyReady: true)

        env.startBackgroundEventObservers()
        try? await Task.sleep(nanoseconds: 50_000_000)

        await queue.emit(.meteredGuardTriggered(pausedCount: 1))
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(env.isMeteredPromptPresented)
        XCTAssertEqual(env.meteredPausedCount, 1)
        XCTAssertEqual(env.meteredRemainingBytes, 40_000)

        // Under .wifiOnly policy, non-forced prompt stays silent.
        env.isMeteredPromptPresented = false
        await netGuard.setPolicy(.wifiOnly)
        await queue.emit(.meteredGuardTriggered(pausedCount: 1))
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(env.isMeteredPromptPresented)
    }

    // MARK: - #47 SectionIconView / SectionIconCatalog (13 Built-in Keys)

    func testAllThirteenBuiltinSectionIconKeysResolveToValidSymbols() {
        let expectedKeys: Set<String> = [
            "brand_bilibili", "brand_x", "brand_youtube", "brand_douyin", "brand_kuaishou", "brand_channels",
            "brand_baidupan", "brand_quark", "brand_123pan", "brand_mega", "brand_telegram", "magnet", "brand_pikpak"
        ]
        XCTAssertEqual(SectionIconCatalog.builtinKeys.count, 13)
        XCTAssertEqual(Set(SectionIconCatalog.builtinKeys), expectedKeys)

        for key in expectedKeys {
            let descriptor = SectionIconCatalog.resolve(key)
            XCTAssertTrue(descriptor.isBuiltin, "Key \(key) must be marked as built-in")
            XCTAssertNotNil(
                UIImage(systemName: descriptor.systemImage),
                "Key \(key) resolved to invalid SF Symbol '\(descriptor.systemImage)'"
            )
            XCTAssertTrue(
                descriptor.brandColorHex != nil || descriptor.usesPrimaryInk,
                "Key \(key) should define a brand color or primary ink"
            )
        }

        // Magnet uses vector glyph shape with a valid SF Symbol menu fallback.
        let magnetDescriptor = SectionIconCatalog.resolve("magnet")
        XCTAssertTrue(magnetDescriptor.usesMagnetShape)
        XCTAssertNotNil(UIImage(systemName: SectionIconCatalog.systemImage(for: "magnet")))

        // Legacy desktop/Android keys, valid SF symbols, and unknown/empty keys all resolve cleanly.
        XCTAssertEqual(SectionIconCatalog.systemImage(for: "music"), "music.note")
        XCTAssertEqual(SectionIconCatalog.systemImage(for: "game"), "gamecontroller")
        XCTAssertEqual(SectionIconCatalog.systemImage(for: "star"), "star")
        XCTAssertEqual(SectionIconCatalog.systemImage(for: ""), "folder")
        XCTAssertEqual(SectionIconCatalog.systemImage(for: "nonexistent_custom_icon_xyz"), "folder")
    }

    // MARK: - #46 Pan Sections Auto-Switch to .parses + Re-parse & Comments Routing

    func testPanSectionOpensInParsesModeAndRestoresDownloadsOnVideoSection() async {
        let videoSec = LibrarySection(id: 1, name: "B站", iconName: "brand_bilibili", kind: .video, itemCount: 1, isBuiltin: true)
        let panSec = LibrarySection(id: 7, name: "百度网盘", iconName: "brand_baidupan", kind: .pan, itemCount: 1, isBuiltin: true)
        let panParse = ParseRecord(
            id: 101,
            kind: .pan,
            parseKey: "pan:baidu:abc",
            title: "设计素材合集",
            platform: "百度网盘",
            sourceURL: "https://pan.baidu.com/s/1abc",
            sectionID: 7
        )
        let library = FakeLibrary(history: [], parseRecords: [panParse], sections: [videoSec, panSec])

        // Opening directly into a pan section switches mode to .parses on reload.
        let vm = LibraryViewModel(library: library, mediaSaver: FakeMediaSaver(), muxer: FakeMuxer(), initialSectionID: 7)
        await vm.reload()
        XCTAssertTrue(vm.isPanSectionActive)
        XCTAssertEqual(vm.mode, .parses)
        XCTAssertEqual(vm.parseRecords.map(\.id), [101])

        // Switching from pan section back to a video section restores .downloads mode.
        vm.selectSection(1)
        XCTAssertFalse(vm.isPanSectionActive)
        XCTAssertEqual(vm.mode, .downloads)

        // Manual switch to .parses on a video section is preserved across reload().
        vm.mode = .parses
        await vm.reload()
        XCTAssertEqual(vm.mode, .parses)

        // Switching back to pan section forces .parses again.
        vm.selectSection(7)
        XCTAssertTrue(vm.isPanSectionActive)
        XCTAssertEqual(vm.mode, .parses)
    }

    func testLibraryReparseRoutesAndCommentEligibility() {
        XCTAssertEqual(
            LibraryViewModel.reparseRoute(sourceURL: "https://www.bilibili.com/video/BV1GJ411x7h7", kind: .video, platform: "B站"),
            .home(url: "https://www.bilibili.com/video/BV1GJ411x7h7", autoSubmit: true)
        )
        XCTAssertEqual(
            LibraryViewModel.reparseRoute(sourceURL: "https://pan.baidu.com/s/1xyz", kind: .pan, platform: "百度网盘"),
            .pan(url: "https://pan.baidu.com/s/1xyz")
        )
        XCTAssertEqual(
            LibraryViewModel.reparseRoute(sourceURL: "https://t.me/swift_news/42", kind: .pan, platform: "Telegram"),
            .telegram(url: "https://t.me/swift_news/42")
        )
        XCTAssertNil(LibraryViewModel.reparseRoute(sourceURL: "   ", kind: .video, platform: "B站"))

        XCTAssertTrue(LibraryViewModel.canFetchComments(platform: "B站", sourceURL: "https://www.bilibili.com/video/BV1GJ411x7h7"))
        XCTAssertTrue(LibraryViewModel.canFetchComments(platform: "YouTube", sourceURL: "https://youtu.be/dQw4w9WgXcQ"))
        XCTAssertFalse(LibraryViewModel.canFetchComments(platform: "百度网盘", sourceURL: "https://pan.baidu.com/s/1xyz"))
        XCTAssertFalse(LibraryViewModel.canFetchComments(platform: "B站", sourceURL: ""))
    }

    // MARK: - #56 First-Launch 3-Page Native Onboarding Sheet

    func testOnboardingTourPagesAndUserDefaultsTourShownFlag() throws {
        XCTAssertEqual(OnboardingState.tourShownKey, "tour_shown")
        XCTAssertEqual(OnboardingView.pages.count, 3)

        for page in OnboardingView.pages {
            XCTAssertFalse(page.title.isEmpty)
            XCTAssertFalse(page.subtitle.isEmpty)
            XCTAssertFalse(page.highlights.isEmpty)
            XCTAssertNotNil(UIImage(systemName: page.systemImage), "Invalid page symbol \(page.systemImage)")
            for highlight in page.highlights {
                XCTAssertFalse(highlight.text.isEmpty)
                XCTAssertNotNil(UIImage(systemName: highlight.systemImage), "Invalid highlight symbol \(highlight.systemImage)")
            }
        }

        let suiteName = "io.github.klaragraff.linkdownloader.test.onboarding.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(OnboardingState.shouldShow(userDefaults: defaults))

        let firstLaunchEnv = AppEnvironment(
            core: .emptyPreview,
            panEngine: FakePanEngine(),
            media: .preview,
            initiallyReady: true,
            onboardingDefaults: defaults,
            suppressOnboarding: false
        )
        XCTAssertTrue(firstLaunchEnv.checkShouldPresentOnboarding())

        firstLaunchEnv.markOnboardingShown()
        XCTAssertTrue(defaults.bool(forKey: "tour_shown"))
        XCTAssertFalse(firstLaunchEnv.checkShouldPresentOnboarding())
        XCTAssertFalse(OnboardingState.shouldShow(userDefaults: defaults))

        // Subsequent app launches do not show onboarding again.
        let secondLaunchEnv = AppEnvironment(
            core: .emptyPreview,
            panEngine: FakePanEngine(),
            media: .preview,
            initiallyReady: true,
            onboardingDefaults: defaults,
            suppressOnboarding: false
        )
        XCTAssertFalse(secondLaunchEnv.checkShouldPresentOnboarding())
    }

    // MARK: - PR 1: Post-Processing Cancellation Mapping, Idle Timer & Background Grace Period

    func testMediaPostProcessorFactoryMapsMediaKitCancelledToCancellationError() async throws {
        struct CancellingMuxer: Muxer {
            func merge(_ request: MuxRequest, onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
                throw MediaKitError.cancelled
            }
            func remuxFragmentedMP4(
                inputURL: URL,
                outputURL: URL,
                onProgress: @escaping @Sendable (Double) -> Void
            ) async throws -> URL {
                throw MediaKitError.cancelled
            }
            func inspectMedia(at url: URL) async throws -> MediaFileInfo { MediaFileInfo() }
            func isMPEGTS(at url: URL) -> Bool { false }
        }
        struct CancellingTSRemuxer: TSRemuxer {
            func remuxTS(inputURL: URL, outputURL: URL) async throws -> URL {
                throw MediaKitError.cancelled
            }
        }
        struct CancellingGifMaker: GifMaker {
            func makeGIF(_ request: GifRequest) async throws -> URL {
                throw MediaKitError.cancelled
            }
        }
        struct CancellingDanmakuComposer: DanmakuComposer {
            func render(videoURL: URL, danmakuXMLURL: URL, outputURL: URL) async throws -> URL {
                throw MediaKitError.cancelled
            }
        }

        let media = MediaServices(
            muxer: CancellingMuxer(),
            tsRemuxer: CancellingTSRemuxer(),
            mediaCaps: FakeMediaCaps(),
            gifMaker: CancellingGifMaker(),
            livePhotoWriter: FakeLivePhotoWriter(),
            clipReader: FakeClipReader(),
            danmakuComposer: CancellingDanmakuComposer()
        )
        let processor = MediaPostProcessorFactory.make(media: media, pythonRuntime: FakePythonRuntime())
        let dummy = URL(fileURLWithPath: "/tmp/dummy.mp4")

        do {
            _ = try await processor.merge(dummy, dummy, dummy) { _ in }
            XCTFail("Expected CancellationError from merge")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError from merge, got \(error)")
        }

        do {
            _ = try await processor.remuxTS(dummy, dummy)
            XCTFail("Expected CancellationError from remuxTS")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError from remuxTS, got \(error)")
        }

        do {
            _ = try await processor.makeGIF(dummy, dummy, 1024) { _ in }
            XCTFail("Expected CancellationError from makeGIF")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError from makeGIF, got \(error)")
        }

        let burn = try XCTUnwrap(processor.burnDanmaku)
        do {
            _ = try await burn(dummy, dummy, dummy, 60, 75) { _ in }
            XCTFail("Expected CancellationError from burnDanmaku")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError from burnDanmaku, got \(error)")
        }
    }

    func testAppEnvironmentCoordinatesIdleTimerAndPostProcessingBackgroundTask() async throws {
        let mergingTask = DownloadTaskRecord(
            id: "merge-bg-1",
            title: "大文件合并",
            platform: "B站",
            optionLabel: "4K",
            status: .merging
        )
        let queue = GroupBEventDownloadQueue(tasks: [mergingTask])
        let core = makeTestCoreServices(downloadQueue: queue)

        var idleStates: [Bool] = []
        var startedBGNames: [String] = []
        var endedBGIDs: [UIBackgroundTaskIdentifier] = []
        var capturedExpiration: (@MainActor () -> Void)?
        let syntheticBGID = UIBackgroundTaskIdentifier(rawValue: 42)

        let env = AppEnvironment(
            core: core,
            panEngine: GroupBTestPanEngine(),
            media: .preview,
            initiallyReady: true,
            suppressOnboarding: true,
            setIdleTimerDisabled: { disabled in
                idleStates.append(disabled)
            },
            beginBackgroundTask: { name, expiration in
                startedBGNames.append(name)
                capturedExpiration = expiration
                return syntheticBGID
            },
            endBackgroundTask: { id in
                endedBGIDs.append(id)
            }
        )

        env.startBackgroundEventObservers()
        try? await Task.sleep(nanoseconds: 40_000_000)

        // Entering `.merging` disables idle timer.
        await queue.emit(.taskUpdated(mergingTask))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(idleStates, [true])

        // Entering background while `.merging` requests `beginBackgroundTask` without immediately pausing.
        env.handleDidEnterBackground()
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(startedBGNames, ["LinkDownloader.PostProcessing"])
        let pausedBeforeExpiry = await queue.pausedCalls
        XCTAssertTrue(pausedBeforeExpiry.isEmpty)

        // When the background task expires, AppEnvironment gracefully pauses the merging task and ends the assertion.
        let expire = try XCTUnwrap(capturedExpiration)
        expire()
        try? await Task.sleep(nanoseconds: 60_000_000)
        let pausedAfterExpiry = await queue.pausedCalls
        XCTAssertEqual(pausedAfterExpiry.map(\.taskID), ["merge-bg-1"])
        XCTAssertEqual(pausedAfterExpiry.map(\.reason), [.backgroundSuspended])
        XCTAssertEqual(endedBGIDs, [syntheticBGID])

        // Transitioning out of post-processing restores idle timer to false.
        let pausedRecord = DownloadTaskRecord(
            id: "merge-bg-1",
            title: "大文件合并",
            platform: "B站",
            optionLabel: "4K",
            status: .paused
        )
        await queue.emit(.taskUpdated(pausedRecord))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(idleStates, [true, false])
    }

    private func makeTestCoreServices(
        downloadQueue: any DownloadQueue = FakeDownloadQueue(),
        netGuard: any NetGuard = FakeNetGuard(),
        library: any Library = FakeLibrary()
    ) -> CoreServices {
        CoreServices(
            paths: .temporary(root: FileManager.default.temporaryDirectory.appendingPathComponent("ld-groupb-test", isDirectory: true)),
            pythonRuntime: FakePythonRuntime(),
            parseService: FakeParseService(),
            downloadQueue: downloadQueue,
            progressStore: FakeProgressStore(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard,
            library: library,
            hostServices: FakeHostServices()
        )
    }
}

private actor GroupBTestNetGuard: NetGuard {
    var policy: MeteredNetworkPolicy
    private var state: NetworkPathState
    private var continuations: [UUID: AsyncStream<NetworkPathState>.Continuation] = [:]

    init(policy: MeteredNetworkPolicy = .ask, state: NetworkPathState = .wifi) {
        self.policy = policy
        self.state = state
    }

    var isBlocked: Bool {
        switch policy {
        case .allow: return false
        case .ask, .wifiOnly: return state == .cellular || state == .constrained
        }
    }

    func currentState() async -> NetworkPathState { state }

    func setPolicy(_ policy: MeteredNetworkPolicy) async {
        self.policy = policy
    }

    func pushState(_ newState: NetworkPathState) async {
        state = newState
        for cont in continuations.values {
            cont.yield(newState)
        }
    }

    func stateStream() async -> AsyncStream<NetworkPathState> {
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

private actor GroupBEventDownloadQueue: DownloadQueue {
    struct PauseCall: Equatable, Sendable {
        let taskID: String
        let reason: PauseReason
    }

    private var items: [DownloadTaskRecord]
    private var continuations: [UUID: AsyncStream<DownloadQueueEvent>.Continuation] = [:]
    private(set) var pausedCalls: [PauseCall] = []

    init(tasks: [DownloadTaskRecord]) {
        self.items = tasks
    }

    func tasks() async -> [DownloadTaskRecord] { items }
    func enqueue(
        media: ParsedMedia,
        optionIndex: Int,
        flags: DownloadFlags,
        clipRange: TimeRangeSeconds?,
        pickedImageIndices: [Int]?
    ) async throws -> DownloadTaskRecord {
        fatalError("Unused in test")
    }
    func pause(taskID: String, reason: PauseReason) async {
        pausedCalls.append(PauseCall(taskID: taskID, reason: reason))
    }
    func resume(taskID: String, bypassMeteredGuard: Bool) async {}
    func cancel(taskID: String) async {}
    func retry(taskID: String) async {}
    func remove(taskID: String) async {}
    func clearFinished() async {}
    func recoverAfterLaunch() async {}
    func pauseAll(reason: PauseReason) async {}
    func resumeHeldByNetwork() async {}

    func emit(_ event: DownloadQueueEvent) {
        for cont in continuations.values {
            cont.yield(event)
        }
    }

    func events() async -> AsyncStream<DownloadQueueEvent> {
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
