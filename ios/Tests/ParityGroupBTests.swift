import CoreKit
import Foundation
import MediaKit
import Network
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
}

@MainActor
final class ParityGroupBTests: XCTestCase {

    func testPanLaunchWaitsForConfirmedNetworkBeforeResuming() async throws {
        let monitor = GroupBFakeNetworkPathMonitor()
        let network = LiveNetGuard(policy: .wifiOnly, pathMonitor: monitor)
        let pan = GroupBTestPanEngine(tasks: [
            PanTask(id: "saved", provider: .baidu, name: "job", status: .running, downloadedBytes: 0, totalBytes: 1)
        ])
        _ = try await pan.pauseForSystem()
        let env = AppEnvironment(
            core: makeTestCoreServices(netGuard: network),
            panEngine: pan,
            media: .preview,
            initiallyReady: true,
            suppressOnboarding: true
        )
        var events = await network.stateStream().makeAsyncIterator()
        await env.reconcilePanAfterLaunch()
        let placeholder = await events.next()
        await env.handleNetworkStateChange(try XCTUnwrap(placeholder))
        let unknownCalls = await pan.resumeAllCallCount
        XCTAssertEqual(unknownCalls, 0)

        monitor.emit(NetworkPathSnapshot(isSatisfied: true, usesCellular: true))
        let cellular = await events.next()
        await env.handleNetworkStateChange(try XCTUnwrap(cellular))
        let cellularCalls = await pan.resumeAllCallCount
        XCTAssertEqual(cellularCalls, 0)

        monitor.emit(NetworkPathSnapshot(isSatisfied: true, usesWiFi: true))
        let wifi = await events.next()
        await env.handleNetworkStateChange(try XCTUnwrap(wifi))
        let wifiCalls = await pan.resumeAllCallCount
        XCTAssertEqual(wifiCalls, 1)
    }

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
        var startedIDsByName: [String: UIBackgroundTaskIdentifier] = [:]
        var endedBGIDs: [UIBackgroundTaskIdentifier] = []
        var capturedExpirationsByName: [String: @MainActor () -> Void] = [:]
        var nextRawID = 41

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
                let assignedID = UIBackgroundTaskIdentifier(rawValue: nextRawID)
                nextRawID += 1
                startedBGNames.append(name)
                startedIDsByName[name] = assignedID
                capturedExpirationsByName[name] = expiration
                return assignedID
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

        // Entering background while `.merging` synchronously acquires both BackgroundHandoff and PostProcessing
        // before any await, without immediately pausing the merge.
        env.handleDidEnterBackground()
        XCTAssertEqual(
            startedBGNames,
            [AppDelegate.backgroundHandoffTaskName, "LinkDownloader.PostProcessing"]
        )
        let handoffBGID = try XCTUnwrap(startedIDsByName[AppDelegate.backgroundHandoffTaskName])
        let postProcessingBGID = try XCTUnwrap(startedIDsByName["LinkDownloader.PostProcessing"])

        try? await Task.sleep(nanoseconds: 60_000_000)
        for _ in 0..<250 where endedBGIDs.count < 1 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let pausedBeforeExpiry = await queue.pausedCalls
        XCTAssertTrue(pausedBeforeExpiry.isEmpty)
        XCTAssertEqual(
            endedBGIDs,
            [handoffBGID],
            "BackgroundHandoff assertion should end on completion while PostProcessing remains active"
        )

        // When the PostProcessing background task expires, AppEnvironment gracefully pauses the merging task
        // (paused, not failed, work dir preserved) and ends the PostProcessing assertion.
        let expirePostProcessing = try XCTUnwrap(capturedExpirationsByName["LinkDownloader.PostProcessing"])
        expirePostProcessing()
        try? await Task.sleep(nanoseconds: 60_000_000)
        for _ in 0..<250 where endedBGIDs.count < 2 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let pausedAfterExpiry = await queue.pausedCalls
        XCTAssertEqual(pausedAfterExpiry.map(\.taskID), ["merge-bg-1"])
        XCTAssertEqual(pausedAfterExpiry.map(\.reason), [.backgroundSuspended])
        XCTAssertTrue(DownloadStateMachine.preservesWorkDirectory(on: .paused, failedDuringDownload: false))
        XCTAssertEqual(endedBGIDs, [handoffBGID, postProcessingBGID])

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

    // MARK: - PR 3D: Synchronous Background Handoff Assertion & Foreground Reclaim

    func testHandleDidEnterBackgroundAcquiresTaskSynchronouslyAndDeduplicatesDoubleTrigger() async throws {
        let running = DownloadTaskRecord(
            id: "sync-bg-1",
            title: "同步断言视频",
            platform: "B站",
            optionLabel: "1080P",
            status: .running
        )
        let queue = GroupBEventDownloadQueue(tasks: [running])
        let transfer = GroupBRecordingBackgroundTransfer()
        let core = makeTestCoreServices(downloadQueue: queue, backgroundTransfer: transfer)

        var startedNames: [String] = []
        var endedIDs: [UIBackgroundTaskIdentifier] = []
        let localID = UIBackgroundTaskIdentifier(rawValue: 91)

        let env = AppEnvironment(
            core: core,
            panEngine: GroupBTestPanEngine(),
            media: .preview,
            initiallyReady: true,
            suppressOnboarding: true,
            beginBackgroundTask: { name, _ in
                startedNames.append(name)
                return localID
            },
            endBackgroundTask: { id in
                endedIDs.append(id)
            }
        )

        // Direct call (single-scene / unit test path) must acquire beginBackgroundTask synchronously before any await.
        env.handleDidEnterBackground()
        XCTAssertEqual(startedNames, [AppDelegate.backgroundHandoffTaskName])
        // Second call in the same background cycle (e.g. SwiftUI scenePhase == .background) is idempotently ignored.
        env.handleDidEnterBackground()
        XCTAssertEqual(startedNames, [AppDelegate.backgroundHandoffTaskName])

        try? await Task.sleep(nanoseconds: 80_000_000)
        let firstCycleBatches = await transfer.handoffBatches
        XCTAssertEqual(firstCycleBatches, [["sync-bg-1"]])
        XCTAssertEqual(endedIDs, [localID])

        // Returning to foreground resets the cycle guard; next cycle using an external assertion from AppDelegate
        // must reuse that assertion and still deduplicate a subsequent scenePhase == .background call.
        env.handleDidBecomeActive()
        try? await Task.sleep(nanoseconds: 50_000_000)

        let externalID = UIBackgroundTaskIdentifier(rawValue: 92)
        var externalEndedIDs: [UIBackgroundTaskIdentifier] = []
        let externalAssertion = BackgroundHandoffAssertion.begin(
            name: AppDelegate.backgroundHandoffTaskName,
            beginTask: { _, _ in externalID },
            endTask: { id in externalEndedIDs.append(id) }
        )

        env.handleDidEnterBackground(assertion: externalAssertion)
        env.handleDidEnterBackground() // SwiftUI scenePhase duplicate

        XCTAssertEqual(startedNames, [AppDelegate.backgroundHandoffTaskName], "External assertion avoids redundant local beginBackgroundTask")

        try? await Task.sleep(nanoseconds: 80_000_000)
        let secondCycleBatches = await transfer.handoffBatches
        XCTAssertEqual(secondCycleBatches, [["sync-bg-1"], ["sync-bg-1"]])
        XCTAssertEqual(externalEndedIDs, [externalID])
    }

    func testHandleDidBecomeActiveReclaimsInOrderAndExpiresInFlightHandoffImmediately() async throws {
        let running = DownloadTaskRecord(
            id: "reclaim-1",
            title: "回前台交还测试",
            platform: "B站",
            optionLabel: "4K",
            status: .running
        )
        let eventLog = GroupBOrderedEventLog()
        let queue = GroupBEventDownloadQueue(tasks: [running], eventLog: eventLog)
        let transfer = GroupBRecordingBackgroundTransfer(
            reclaimResult: ["reclaim-1", "reclaim-2"],
            eventLog: eventLog
        )

        let handoffStarted = expectation(description: "In-flight handoff started")
        let handoffGate = GroupBAsyncGate()
        let isExpiredBox = GroupBLockedBox<(@Sendable () -> Bool)?>(nil)
        await transfer.setHandoffHook { isExpired in
            isExpiredBox.set(isExpired)
            handoffStarted.fulfill()
            await handoffGate.wait()
        }

        let core = makeTestCoreServices(downloadQueue: queue, backgroundTransfer: transfer)
        let env = AppEnvironment(
            core: core,
            panEngine: GroupBTestPanEngine(),
            media: .preview,
            initiallyReady: true,
            suppressOnboarding: true,
            beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 101) },
            endBackgroundTask: { _ in }
        )

        env.handleDidEnterBackground()
        await fulfillment(of: [handoffStarted], timeout: 2.0)

        let isExpired = try XCTUnwrap(isExpiredBox.get())
        XCTAssertFalse(isExpired(), "isExpired should be false while still in background")

        // Returning to foreground must flip isExpired() to true immediately (synchronously).
        env.handleDidBecomeActive()
        XCTAssertTrue(isExpired(), "isExpired must immediately return true upon returning to foreground")

        await handoffGate.open()
        try? await Task.sleep(nanoseconds: 100_000_000)

        let recordedEvents = eventLog.snapshot()
        XCTAssertEqual(
            recordedEvents,
            [
                "reclaimAllToForeground",
                "reclaimFromBackground:reclaim-1,reclaim-2",
                "reconcilePendingChunks"
            ]
        )
        let reclaimedBatches = await queue.reclaimedTaskIDBatches
        XCTAssertEqual(reclaimedBatches, [["reclaim-1", "reclaim-2"]])
    }

    func testBackgroundDownloadingExcludedFromHandoffCandidatesButControlledByNetGuard() async throws {
        let running = DownloadTaskRecord(
            id: "v-running",
            title: "前台下载",
            platform: "B站",
            optionLabel: "1080P",
            status: .running
        )
        let bgDownloading = DownloadTaskRecord(
            id: "v-bg-downloading",
            title: "已在后台传输",
            platform: "B站",
            optionLabel: "4K",
            status: .backgroundDownloading,
            downloadedBytes: 50_000_000,
            totalBytes: 250_000_000
        )
        let merging = DownloadTaskRecord(
            id: "v-merging",
            title: "合并中",
            platform: "B站",
            optionLabel: "4K",
            status: .merging
        )

        let queue = GroupBEventDownloadQueue(tasks: [running, bgDownloading, merging])
        let transfer = GroupBRecordingBackgroundTransfer()
        let netGuard = GroupBTestNetGuard(policy: .ask, state: .wifi)
        let core = makeTestCoreServices(
            downloadQueue: queue,
            backgroundTransfer: transfer,
            netGuard: netGuard
        )

        let env = AppEnvironment(
            core: core,
            panEngine: GroupBTestPanEngine(),
            media: .preview,
            initiallyReady: true,
            suppressOnboarding: true,
            beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 111) },
            endBackgroundTask: { _ in }
        )

        env.handleDidEnterBackground()
        try? await Task.sleep(nanoseconds: 80_000_000)

        let handedOff = await transfer.handoffBatches
        XCTAssertEqual(handedOff, [["v-running"]], ".backgroundDownloading and .merging must not enter handoffCandidateIDs")

        // Verify a queue containing ONLY a `.backgroundDownloading` task is controlled by NetGuard on cellular and waitForWiFi.
        let bgOnlyQueue = GroupBEventDownloadQueue(tasks: [bgDownloading])
        let bgOnlyCore = makeTestCoreServices(downloadQueue: bgOnlyQueue, netGuard: netGuard)
        let bgOnlyEnv = AppEnvironment(
            core: bgOnlyCore,
            panEngine: GroupBTestPanEngine(),
            media: .preview,
            initiallyReady: true,
            suppressOnboarding: true
        )

        await netGuard.pushState(.cellular)
        await bgOnlyEnv.handleNetworkStateChange(.cellular)
        XCTAssertTrue(bgOnlyEnv.isMeteredPromptPresented)
        XCTAssertEqual(bgOnlyEnv.meteredPausedCount, 1)
        let pauseAllReasonsAfterCellular = await bgOnlyQueue.pauseAllReasons
        XCTAssertEqual(pauseAllReasonsAfterCellular, [.meteredNetwork])

        // waitForWiFi also pauses `.backgroundDownloading` tasks.
        await bgOnlyEnv.waitForWiFi()
        XCTAssertFalse(bgOnlyEnv.isMeteredPromptPresented)
        let pauseAllReasonsAfterWaitForWiFi = await bgOnlyQueue.pauseAllReasons
        XCTAssertEqual(pauseAllReasonsAfterWaitForWiFi, [.meteredNetwork, .meteredNetwork])
    }

    func testAppEnvironmentNeverPromptsOnWiFiVariantsIncludingHotspotConstrainedAndInitialUnknown() async throws {
        let video = DownloadTaskRecord(
            id: "v-wifi-only",
            title: "Wi-Fi 下载任务",
            platform: "B站",
            optionLabel: "4K",
            status: .running,
            downloadedBytes: 50_000_000,
            totalBytes: 500_000_000
        )
        let queue = GroupBEventDownloadQueue(tasks: [video])
        let pathMonitor = GroupBFakeNetworkPathMonitor()
        let netGuard = LiveNetGuard(
            policy: .ask,
            startMonitor: true,
            consentForgetDelaySeconds: 60.0,
            pathMonitor: pathMonitor
        )
        let core = makeTestCoreServices(downloadQueue: queue, netGuard: netGuard)
        let env = AppEnvironment(
            core: core,
            panEngine: GroupBTestPanEngine(),
            media: .preview,
            initiallyReady: true,
            suppressOnboarding: true
        )
        env.startBackgroundEventObservers()
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Initial unknown state before monitor delivers first update must never prompt or pause.
        XCTAssertFalse(env.isMeteredPromptPresented)
        var pauseReasons = await queue.pauseAllReasons
        XCTAssertTrue(pauseReasons.isEmpty)

        // Wi-Fi only, Wi-Fi + cellular available, expensive Wi-Fi (hotspot), and constrained Wi-Fi.
        let wifiSnapshots: [NetworkPathSnapshot] = [
            NetworkPathSnapshot(isSatisfied: true, usesWiFi: true, availableInterfaceTypes: [.wifi]),
            NetworkPathSnapshot(isSatisfied: true, usesWiFi: true, availableInterfaceTypes: [.wifi, .cellular]),
            NetworkPathSnapshot(isSatisfied: true, usesWiFi: true, availableInterfaceTypes: [.wifi, .cellular], isExpensive: true),
            NetworkPathSnapshot(isSatisfied: true, usesWiFi: true, availableInterfaceTypes: [.wifi, .cellular], isExpensive: true, isConstrained: true)
        ]
        for snapshot in wifiSnapshots {
            pathMonitor.emit(snapshot)
            try? await Task.sleep(nanoseconds: 40_000_000)
            XCTAssertFalse(env.isMeteredPromptPresented)
            let state = await netGuard.currentState()
            XCTAssertEqual(state, .wifi)
        }

        // Even a stale `.meteredGuardTriggered` event while on Wi-Fi must never present the prompt.
        await queue.emit(.meteredGuardTriggered(pausedCount: 1))
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertFalse(env.isMeteredPromptPresented)
        pauseReasons = await queue.pauseAllReasons
        XCTAssertTrue(pauseReasons.isEmpty)
    }

    func testAppEnvironmentRemembersUserDeclinedWaitForWiFiAndDoesNotReprompt() async throws {
        let video = DownloadTaskRecord(
            id: "v-decline",
            title: "蜂窝测试视频",
            platform: "B站",
            optionLabel: "1080P",
            status: .running,
            downloadedBytes: 20_000_000,
            totalBytes: 200_000_000
        )
        let queue = GroupBEventDownloadQueue(tasks: [video])
        let pathMonitor = GroupBFakeNetworkPathMonitor()
        let netGuard = LiveNetGuard(
            policy: .ask,
            startMonitor: true,
            consentForgetDelaySeconds: 60.0,
            pathMonitor: pathMonitor
        )
        let core = makeTestCoreServices(downloadQueue: queue, netGuard: netGuard)
        let env = AppEnvironment(
            core: core,
            panEngine: GroupBTestPanEngine(),
            media: .preview,
            initiallyReady: true,
            suppressOnboarding: true
        )
        env.startBackgroundEventObservers()
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Genuine cellular-only path triggers pause and prompt once.
        pathMonitor.emit(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFi: false,
            usesWiredEthernet: false,
            usesCellular: true,
            availableInterfaceTypes: [.cellular],
            isExpensive: true
        ))
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(env.isMeteredPromptPresented)

        // User says no ("等连上 Wi-Fi").
        await env.waitForWiFi()
        XCTAssertFalse(env.isMeteredPromptPresented)
        let declined = await netGuard.hasDeclinedCellularPrompt
        XCTAssertTrue(declined)

        // Offline -> cellular flicker, repeated handleNetworkStateChange, and new `.meteredGuardTriggered` must NOT re-prompt.
        pathMonitor.emit(NetworkPathSnapshot(isSatisfied: false, usesCellular: true))
        try? await Task.sleep(nanoseconds: 40_000_000)
        pathMonitor.emit(NetworkPathSnapshot(isSatisfied: true, usesCellular: true, isExpensive: true))
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertFalse(env.isMeteredPromptPresented)

        await env.handleNetworkStateChange(.cellular)
        XCTAssertFalse(env.isMeteredPromptPresented)

        await queue.emit(.meteredGuardTriggered(pausedCount: 1))
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertFalse(env.isMeteredPromptPresented)

        // No-op policy save (e.g. saving unrelated settings) must NOT re-prompt.
        await netGuard.setPolicy(.ask)
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertFalse(env.isMeteredPromptPresented)
    }

    private func makeTestCoreServices(
        downloadQueue: any DownloadQueue = FakeDownloadQueue(),
        backgroundTransfer: any BackgroundTransfer = FakeBackgroundTransfer(),
        netGuard: any NetGuard = FakeNetGuard(),
        library: any Library = FakeLibrary()
    ) -> CoreServices {
        CoreServices(
            paths: .temporary(root: FileManager.default.temporaryDirectory.appendingPathComponent("ld-groupb-test", isDirectory: true)),
            pythonRuntime: FakePythonRuntime(),
            parseService: FakeParseService(),
            downloadQueue: downloadQueue,
            progressStore: FakeProgressStore(),
            backgroundTransfer: backgroundTransfer,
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
    private let eventLog: GroupBOrderedEventLog?
    private(set) var pausedCalls: [PauseCall] = []
    private(set) var pauseAllReasons: [PauseReason] = []
    private(set) var reclaimedTaskIDBatches: [[String]] = []

    init(tasks: [DownloadTaskRecord], eventLog: GroupBOrderedEventLog? = nil) {
        self.items = tasks
        self.eventLog = eventLog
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
    func pauseAll(reason: PauseReason) async {
        pauseAllReasons.append(reason)
    }
    func resumeHeldByNetwork() async {}
    func reclaimFromBackground(taskIDs: [String]) async {
        reclaimedTaskIDBatches.append(taskIDs)
        eventLog?.append("reclaimFromBackground:\(taskIDs.joined(separator: ","))")
    }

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

private final class GroupBLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private final class GroupBOrderedEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private actor GroupBAsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private actor GroupBRecordingBackgroundTransfer: BackgroundTransfer {
    private let reclaimResult: [String]
    private let eventLog: GroupBOrderedEventLog?
    private var handoffHook: (@Sendable ((@Sendable () -> Bool)?) async -> Void)?
    private(set) var handoffBatches: [[String]] = []

    init(reclaimResult: [String] = [], eventLog: GroupBOrderedEventLog? = nil) {
        self.reclaimResult = reclaimResult
        self.eventLog = eventLog
    }

    func setHandoffHook(_ hook: (@Sendable ((@Sendable () -> Bool)?) async -> Void)?) {
        handoffHook = hook
    }

    func beginContinuedProcessing(taskID: String, title: String) async {}
    func updateContinuedProgress(taskID: String, completedBytes: Int64, totalBytes: Int64) async {}
    func endContinuedProcessing(taskID: String, success: Bool) async {}
    func prepareHandoff(taskID: String) async throws -> [BackgroundChunkRange] { [] }
    func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) async {
        completionHandler()
    }

    func reconcilePendingChunks() async throws -> Int {
        eventLog?.append("reconcilePendingChunks")
        return 0
    }

    func reconcilePendingChunks(forTaskID taskID: String) async throws -> Int { 0 }

    func handleAppDidEnterBackground(
        activeTaskIDs: [String],
        isExpired: (@Sendable () -> Bool)?,
        onPauseTask: @escaping @Sendable (String) async -> Void
    ) async {
        handoffBatches.append(activeTaskIDs)
        if let handoffHook {
            await handoffHook(isExpired)
        }
    }

    func cancelAndReclaim(taskID: String, flushCompleted: Bool) async -> Bool { false }

    func reclaimAllToForeground() async -> [String] {
        eventLog?.append("reclaimAllToForeground")
        return reclaimResult
    }

    func isContinuedProcessingActive(for taskID: String) async -> Bool { false }
}

private final class GroupBFakeNetworkPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: DispatchQueue?
    private var handler: (@Sendable (NetworkPathSnapshot) -> Void)?

    func start(queue: DispatchQueue, handler: @escaping @Sendable (NetworkPathSnapshot) -> Void) {
        lock.lock()
        self.queue = queue
        self.handler = handler
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        self.handler = nil
        lock.unlock()
    }

    func emit(_ snapshot: NetworkPathSnapshot) {
        let (targetQueue, targetHandler): (DispatchQueue?, (@Sendable (NetworkPathSnapshot) -> Void)?) = lock.withLock {
            (queue, handler)
        }
        guard let targetHandler else { return }
        if let targetQueue {
            targetQueue.async { targetHandler(snapshot) }
        } else {
            targetHandler(snapshot)
        }
    }
}
