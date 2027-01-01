import AVFoundation
import CoreGraphics
import CoreKit
import CoreMedia
import CryptoKit
import Foundation
import MediaKit
import PanKit
import UIKit
import XCTest
@testable import LinkDownloader

#if canImport(Pan)
import Pan
#endif

/// End-to-end integration tests for WO-08:
/// 1. Live app assembly (`AppEnvironment.live()`), router persistence, AppDelegate forwarding, and cold-start watchdog.
/// 2. Real embedded `Python.xcframework` in Simulator (`extract_urls`, `diagnostics`, `help_json`, `parse` error structure).
/// 3. Real `Pan.xcframework` (`ping`, `listTasks`, `RemuxTS`) when linked (or PanEngine seam verification before WO-04 merge).
/// 4. End-to-end `LiveDownloadQueue` + `GRDBDownloadStore` + `AVFoundationMuxer` + `NativeMediaSaver` pipeline
///    and `LiveBackgroundTransfer` chunk reconciliation SHA-256 verification.
final class IntegrationTests: XCTestCase {

    // MARK: - 1. Assembly, Router Persistence, AppDelegate, Cold Start & Watchdog

    @MainActor
    func testAppEnvironmentLiveWiresAllProductionServices() throws {
        let tempRoot = try makeTempDirectory(prefix: "env-live")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths.temporary(root: tempRoot)
        let (suiteName, defaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "env-live")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferencesStore = try XCTUnwrap(UserDefaultsPreferencesStore(suiteName: suiteName))
        let keychain = KeychainStore.inMemory()

        do {
            let start = CFAbsoluteTimeGetCurrent()
            let env = AppEnvironment.live(
                paths: paths,
                keychainStore: keychain,
                preferencesStore: preferencesStore,
                onboardingDefaults: defaults
            )
            let initMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            try AppTestIsolationGuard.assertIsolatedEnvironment(env, label: "testAppEnvironmentLive")

            XCTAssertTrue(env.core.pythonRuntime is EmbeddedPythonRuntime)
            XCTAssertTrue(env.core.hostServices is HostServicesImpl)
            XCTAssertTrue(env.core.parseService is PythonParseService)
            XCTAssertTrue(env.core.downloadStore is GRDBDownloadStore)
            XCTAssertTrue(env.core.progressStore is LiveProgressStore)
            XCTAssertTrue(env.core.downloadQueue is LiveDownloadQueue)
            XCTAssertTrue(env.core.backgroundTransfer is LiveBackgroundTransfer)
            XCTAssertTrue(env.core.netGuard is LiveNetGuard)
            XCTAssertTrue(env.core.mediaSaver is NativeMediaSaver)
            XCTAssertTrue(env.core.library is PythonLibraryService)
            XCTAssertTrue(env.core.authService is PythonAuthService)
            XCTAssertTrue(env.core.coreUpdateService is PythonCoreUpdateService)
            XCTAssertTrue(env.core.helpService is PythonHelpService)
            XCTAssertTrue(env.core.preferencesStore is UserDefaultsPreferencesStore)

            XCTAssertTrue(env.media.muxer is AVFoundationMuxer)
            XCTAssertTrue(env.media.mediaCaps is VideoToolboxMediaCaps)
            XCTAssertTrue(env.media.gifMaker is ImageIOGifMaker)
            XCTAssertTrue(env.media.livePhotoWriter is PhotosLivePhotoWriter)
            XCTAssertTrue(env.media.clipReader is AVAssetClipReader)
            XCTAssertTrue(env.media.danmakuComposer is MetalDanmakuComposer)

            // Live environment waits for background bootstrap before reporting ready so first frame renders immediately.
            XCTAssertFalse(env.isEngineReady)
            XCTAssertLessThan(initMs, 250.0, "AppEnvironment.live() init should stay fast and non-blocking on main thread")
        }
    }

    @MainActor
    func testAppRouterPersistsAndRestoresDestinationAcrossLaunches() {
        let suiteName = "io.github.klaragraff.linkdownloader.test.router.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = AppRouter(userDefaults: defaults, restorePersistedDestination: true)
        XCTAssertEqual(first.destination, .home)

        first.navigate(to: .library(sectionID: 42, focusSearch: true))
        XCTAssertEqual(first.destination, .library(sectionID: 42, focusSearch: true))

        // On relaunch, sectionID is restored while transient focusSearch is reset to false.
        let second = AppRouter(userDefaults: defaults, restorePersistedDestination: true)
        XCTAssertEqual(second.destination, .library(sectionID: 42, focusSearch: false))

        second.navigate(to: .tasks)
        let third = AppRouter(userDefaults: defaults, restorePersistedDestination: true)
        XCTAssertEqual(third.destination, .tasks)

        // Deep link tab navigation also persists.
        third.handleIncomingURL(URL(string: "linkdl://open?tab=pan")!)
        let fourth = AppRouter(userDefaults: defaults, restorePersistedDestination: true)
        XCTAssertEqual(fourth.destination, .pan)
    }

    @MainActor
    func testAppDelegateForwardsBackgroundSessionEvents() {
        let spy = SpyBackgroundTransfer()
        let delegate = AppDelegate()
        delegate.backgroundTransfer = spy

        let completionExpectation = expectation(description: "Background URLSession completionHandler called")
        delegate.application(
            UIApplication.shared,
            handleEventsForBackgroundURLSession: LiveBackgroundTransfer.defaultSessionIdentifier
        ) {
            completionExpectation.fulfill()
        }

        wait(for: [completionExpectation], timeout: 2.0)
        XCTAssertEqual(spy.receivedIdentifiers, [LiveBackgroundTransfer.defaultSessionIdentifier])
    }

    @MainActor
    func testAppDelegateDidEnterBackgroundNotificationTriggersSynchronousAssertionAndEndsAfterHandoff() async throws {
        let runningTask = DownloadTaskRecord(
            id: "int-bg-handoff-1",
            title: "后台同步断言测试",
            platform: "B站",
            optionLabel: "1080P",
            status: .running
        )
        let queue = FakeDownloadQueue(initialTasks: [runningTask])
        let spy = SpyBackgroundTransfer()
        let handoffEntered = expectation(description: "BackgroundTransfer.handleAppDidEnterBackground entered")
        let handoffGate = AsyncGate()
        spy.onHandoff = { isExpired in
            let expiredAtEntry = isExpired?() ?? true
            handoffEntered.fulfill()
            await handoffGate.wait()
            return expiredAtEntry
        }

        let tempRoot = try makeTempDirectory(prefix: "appdelegate-bg")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let (suiteName, defaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "appdelegate-bg")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let core = CoreServices(
            paths: .temporary(root: tempRoot),
            pythonRuntime: FakePythonRuntime(),
            parseService: FakeParseService(),
            downloadQueue: queue,
            progressStore: FakeProgressStore(),
            backgroundTransfer: spy,
            netGuard: FakeNetGuard(),
            library: FakeLibrary(),
            hostServices: FakeHostServices()
        )
        let env = AppEnvironment(
            core: core,
            panEngine: FakePanEngine(),
            media: .preview,
            initiallyReady: true,
            onboardingDefaults: defaults,
            suppressOnboarding: true
        )

        let center = NotificationCenter()
        let delegate = AppDelegate()
        delegate.notificationCenter = center
        delegate.appEnvironment = env
        delegate.backgroundTransfer = spy

        let syntheticID = UIBackgroundTaskIdentifier(rawValue: 707)
        var startedNames: [String] = []
        var startedOnMain: [Bool] = []
        var endedIDs: [UIBackgroundTaskIdentifier] = []
        let endedExpectation = expectation(description: "endBackgroundTask called after handoff")

        delegate.beginBackgroundTask = { name, _ in
            startedNames.append(name)
            startedOnMain.append(Thread.isMainThread)
            return syntheticID
        }
        delegate.endBackgroundTask = { id in
            endedIDs.append(id)
            if id == syntheticID {
                endedExpectation.fulfill()
            }
        }
        delegate.registerDidEnterBackgroundObserver()

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        // Assertion must be acquired synchronously on the main thread before post() returns.
        XCTAssertEqual(startedNames, [AppDelegate.backgroundHandoffTaskName])
        XCTAssertEqual(startedOnMain, [true])
        XCTAssertTrue(endedIDs.isEmpty)

        await fulfillment(of: [handoffEntered], timeout: 2.0)
        XCTAssertEqual(spy.handoffBatches, [["int-bg-handoff-1"]])
        XCTAssertTrue(endedIDs.isEmpty, "Assertion must remain active while handoff is still executing")

        await handoffGate.open()
        await fulfillment(of: [endedExpectation], timeout: 2.0)

        XCTAssertEqual(endedIDs, [syntheticID])
        XCTAssertEqual(spy.expiredAtEntryValues, [false])
    }

    @MainActor
    func testMainThreadWatchdogRecordsZeroStallsDuringNormalExecution() async throws {
        let watchdog = MainThreadWatchdog(thresholdMs: 100.0, pollIntervalMs: 25.0)
        watchdog.resetStats()
        watchdog.start()
        defer { watchdog.stop() }

        // Simulate lightweight UI state updates for 250 ms without blocking the main thread.
        for _ in 0..<5 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(watchdog.stallCount, 0, "Normal UI idle loop should not trigger main-thread 100 ms watchdog")
        XCTAssertGreaterThanOrEqual(AppDelegate.elapsedSinceProcessStartMs(), 0)
    }

    // MARK: - 2. Real Embedded Python.xcframework in iOS Simulator

    func testRealEmbeddedPythonRuntimeDiagnosticsExtractHelpAndStructuredParseError() async throws {
        let (runtime, parseService, helpService) = await MainActor.run {
            let core = AppEnvironment.sharedLive.core
            return (core.pythonRuntime, core.parseService, core.helpService)
        }

        // Start CPython 3.13 off the main thread (idempotent if App bootstrap already started it).
        try await runtime.start()

        let diag = await runtime.diagnostics()
        XCTAssertTrue(diag.isReady, "Embedded Python runtime should report ready")
        XCTAssertTrue(
            diag.pythonVersion.hasPrefix("3.13"),
            "Expected CPython 3.13, got: \(diag.pythonVersion)"
        )
        XCTAssertFalse(diag.ytdlpVersion.isEmpty, "Bundled yt-dlp version should be reported")

        // 1) extract_urls via real ios_bridge.py -> android_bridge.py
        let shareText = "快来看这个视频 https://www.bilibili.com/video/BV1GJ411x7h7 还有 https://youtu.be/dQw4w9WgXcQ"
        let extracted = await parseService.extractURLs(from: shareText)
        XCTAssertEqual(extracted.count, 2)
        XCTAssertTrue(extracted[0].contains("BV1GJ411x7h7"))
        XCTAssertTrue(extracted[1].contains("youtu.be"))

        // 2) help_json via real app/help_guide.py
        let help = try await helpService.loadHelpGuide()
        XCTAssertFalse(help.tour.isEmpty || (help.usage.isEmpty && help.faq.isEmpty), "help_json should return bundled help content")

        // 3) parse error structure on an invalid URL (offline-safe, exercises explain.py + error decoding)
        do {
            _ = try await parseService.parseOutcome(
                url: "https://invalid.local.test/nonexistent-video-404",
                probeCollection: false,
                cardID: "integration-err-card",
                onNote: { _ in true }
            )
            XCTFail("Invalid local URL should return a structured ParseErrorInfo")
        } catch let info as ParseErrorInfo {
            XCTAssertFalse(info.title.isEmpty, "ParseErrorInfo should include a human-readable title")
        } catch {
            // Network/DNS errors wrapped as PythonBridgeError are also acceptable only if non-empty
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    // MARK: - 3. Pan.xcframework / PanEngine Seam & RemuxTS Verification

    func testPanEngineSeamAndEventRelayToProgressStore() async throws {
        let tempRoot = try makeTempDirectory(prefix: "pan-seam")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let keychain = KeychainStore.inMemory()
        let assembly = PanEngineSeam.make(
            paths: paths,
            keychainStore: keychain,
            muxer: AVFoundationMuxer(),
            appVersion: "0.1.0"
        )

        #if canImport(Pan)
        XCTAssertTrue(assembly.isLive, "PanEngineSeam should wire LivePanEngine when Pan.xcframework is linked")
        // Go panmobile is a process-wide singleton already hosted by AppEnvironment.sharedLive (like CPython).
        let (panEngine, isSharedLive) = await MainActor.run {
            (AppEnvironment.sharedLive.panEngine, AppEnvironment.sharedLive.isPanEngineLive)
        }
        XCTAssertTrue(isSharedLive, "AppEnvironment.sharedLive should use LivePanEngine when Pan.xcframework is linked")
        #else
        let panEngine = assembly.engine
        #endif

        try await panEngine.start()
        let pong = try await panEngine.ping()
        XCTAssertFalse(pong.isEmpty)
        _ = try await panEngine.listTasks()

        // Verify PanEvent -> LiveProgressStore relay plumbing.
        let progressStore = LiveProgressStore()
        let relay = PanEngineSeam.startEventRelay(
            panEngine: panEngine,
            progressStore: progressStore,
            onTasksChanged: { _ in }
        )
        defer { relay.cancel() }

        // Verify Keychain 64-hex Pan secret provisioning works deterministically.
        PanEngineSeam.ensureKeychainSecretProvisioned(keychainStore: keychain)
        let hexKey = try keychain.readSecretString(account: StoragePaths.Keychain.panEngineKeyAccount)
        XCTAssertEqual(hexKey?.count, 64)
    }

    func testPanFrameworkRemuxTSAndAVFoundationOpen() async throws {
        let muxer = AVFoundationMuxer()
        let repoSample = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // ios
            .appendingPathComponent("spikes/remux/samples/h264_aac.ts")

        if FileManager.default.fileExists(atPath: repoSample.path) {
            XCTAssertTrue(muxer.isMPEGTS(at: repoSample), "Sample h264_aac.ts must be detected as MPEG-TS")
        }

        #if canImport(Pan)
        // Once WO-04 merges Pan.xcframework & GomobileTSRemuxer, run full live RemuxTS + AVFoundation validation:
        guard FileManager.default.fileExists(atPath: repoSample.path) else {
            throw XCTSkip("Sample TS file not found at \(repoSample.path)")
        }
        let tempRoot = try makeTempDirectory(prefix: "pan-remux")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let outputMP4 = tempRoot.appendingPathComponent("remuxed.mp4")
        let remuxer = PanEngineSeam.make(
            paths: StoragePaths(
                applicationSupport: tempRoot,
                documents: tempRoot,
                caches: tempRoot
            ),
            keychainStore: KeychainStore.inMemory(),
            muxer: muxer,
            appVersion: "0.1.0"
        ).tsRemuxer

        let resultURL = try await remuxer.remuxTS(inputURL: repoSample, outputURL: outputMP4)
        let info = try await muxer.inspectMedia(at: resultURL)
        XCTAssertGreaterThan(info.durationSeconds, 0.5)
        XCTAssertFalse(info.videoCodecFourCC.isEmpty)
        XCTAssertFalse(info.audioCodecFourCC.isEmpty)

        let asset = AVURLAsset(url: resultURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(videoTracks.count, 1)
        XCTAssertEqual(audioTracks.count, 1)
        let vDur = try await videoTracks[0].load(.timeRange).duration.seconds
        let aDur = try await audioTracks[0].load(.timeRange).duration.seconds
        XCTAssertEqual(vDur, aDur, accuracy: 0.25, "Remuxed video and audio durations should match")

        // Pictures of one file and sound of another, as in HLS with a separate sound playlist.
        let pairURL = try await remuxer.remuxTSPair(
            videoURL: repoSample, audioURL: repoSample, outputURL: tempRoot.appendingPathComponent("pair.mp4")
        )
        let pair = try await muxer.inspectMedia(at: pairURL)
        XCTAssertTrue(pair.isPlayable)
        XCTAssertEqual(pair.durationSeconds, info.durationSeconds, accuracy: 0.1)
        #else
        throw XCTSkip("Pan.xcframework (WO-04) not yet merged into ios; PanEngine seam verified separately.")
        #endif
    }

    // MARK: - 4. End-to-End DownloadQueue + GRDB + AVFoundationMuxer + Background Chunk SHA-256

    func testDownloadQueueGRDBAndAVFoundationMuxerEndToEndPipeline() async throws {
        try await checkDanmakuDownload()
    }

    func testDanmakuClipUsesLiveHandleAndRelativeTime() async throws {
        try await checkDanmakuDownload(requestClip: true, exportClip: true)
    }

    func testDanmakuLocalClipUsesRelativeTime() async throws {
        try await checkDanmakuDownload(requestClip: true)
    }

    func testDanmakuFailedBurnKeepsLocalClipRelativeTime() async throws {
        try await checkDanmakuDownload(requestClip: true, failBurn: true)
    }

    func testDanmakuBurnedMarkerSurvivesBothCaps() async throws {
        let root = try makeTempDirectory(prefix: "burned")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let saver = NativeMediaSaver(paths: paths, playabilityChecker: { _ in true })
        let lookup = DanmakuFileLookup(paths: paths, saver: saver)
        let source = root.appendingPathComponent("source.mp4")
        try Data([1]).write(to: source)
        for letter in ["T", "视"] {
            let name = String(repeating: letter, count: 80) + " [HDR真彩1080P60帧] [弹幕版]"
            let saved = try await saver.saveVideo(fileURL: source, suggestedFilename: name + ".mp4", destination: .files)
            let xml = try await saver.saveExtra(fileURL: source, category: .danmaku, filename: name + ".xml")
            let stem = try XCTUnwrap(URL(string: saved.primaryURI)).deletingPathExtension().lastPathComponent
            XCTAssertEqual(stem, xml.deletingPathExtension().lastPathComponent)
            XCTAssertTrue(stem.hasSuffix(" [弹幕版]"))
            XCTAssertLessThanOrEqual(stem.count, 100)
            XCTAssertLessThanOrEqual(stem.utf8.count + 4, 200)
            try lookup.associate(xml: xml, with: saved.primaryURI)
            XCTAssertNil(lookup.liveURL(stem: stem, history: nil, assetURI: saved.primaryURI))
        }
    }

    func testDanmakuPhotosNamesDoNotAlias() async throws {
        let root = try makeTempDirectory(prefix: "photos-xml")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let saver = NativeMediaSaver(paths: paths)
        let lookup = DanmakuFileLookup(paths: paths, saver: saver)
        let source = root.appendingPathComponent("source.xml")
        for id in ["clip", "whole"] {
            try Data(id.utf8).write(to: source)
            let xml = try await saver.saveExtra(fileURL: source, category: .danmaku, filename: "Test [1080P].xml")
            try lookup.associate(xml: xml, with: "photos://" + id)
        }
        for id in ["clip", "whole"] {
            let reopened = DanmakuFileLookup(paths: paths, saver: saver)
            let url = try XCTUnwrap(reopened.liveURL(stem: "Test [1080P]", history: nil, assetURI: "photos://" + id))
            XCTAssertEqual(try Data(contentsOf: url), Data(id.utf8))
        }
        XCTAssertNil(lookup.liveURL(stem: "Test [1080P]", history: nil, assetURI: "photos://unrelated"))
    }

    private func checkDanmakuDownload(requestClip: Bool = false, exportClip: Bool = false,
                                      failBurn: Bool = false) async throws {
        let tempRoot = try makeTempDirectory(prefix: "e2e-queue-mux")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )

        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(
            initial: AppPreferences(saveDestination: .files)
        )
        let mediaSaver = NativeMediaSaver(paths: paths)
        let library = FakeLibrary()
        let muxer = AVFoundationMuxer()
        let mediaServices = MediaServices(
            muxer: muxer,
            tsRemuxer: FakeTSRemuxer(),
            mediaCaps: VideoToolboxMediaCaps(),
            gifMaker: ImageIOGifMaker(),
            livePhotoWriter: FakeLivePhotoWriter(),
            clipReader: AVAssetClipReader(),
            danmakuComposer: FakeDanmakuComposer()
        )

        // Mock Python runtime that writes real synthetic H.264 video + AAC audio files into workDir.
        let mockRuntime = SyntheticDownloadPythonRuntime()
        let bgTransfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: mockRuntime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: NoopNotifier(),
            paths: paths
        )
        var postProcessor = MediaPostProcessorFactory.make(
            media: mediaServices,
            pythonRuntime: mockRuntime
        )
        postProcessor.exportClip = { record, _, _, work, _ in
            guard exportClip else { return nil }
            let file = work.appendingPathComponent("clip.mp4")
            try await MP4MergerWiringTests.writeSyntheticH264Video(to: file, durationSeconds: 15)
            return .init(outputURL: file, title: record.title, tag: "1080P", optionIndex: 0)
        }
        postProcessor.burnDanmaku = { _, _, _, _, _, _ in throw CocoaError(.fileWriteUnknown) }
        let old = tempRoot.appendingPathComponent("old.xml")
        try Data("previous".utf8).write(to: old)
        let previous = try await mediaSaver.saveExtra(fileURL: old, category: .danmaku, filename: "端到端合并验证 [1080P].xml")
        let queue = LiveDownloadQueue(
            store: store,
            progressStore: progressStore,
            pythonRuntime: mockRuntime,
            mediaSaver: mediaSaver,
            library: library,
            backgroundTransfer: bgTransfer,
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: postProcessor,
            notifier: NoopNotifier(),
            maxConcurrentDownloads: 1
        )

        let media = ParsedMedia(
            id: "e2e-1",
            key: "ios:live-handle", videoKey: "BiliBili:BV123",
            title: "端到端合并验证",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BV1GJ411x7h7",
            durationSeconds: 45.0,
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", sizeBytes: 120_000, tag: "1080P")],
            hasDanmaku: true
        )

        let enqueued = try await queue.enqueue(
            media: media,
            optionIndex: 0,
            flags: DownloadFlags(danmaku: failBurn),
            clipRange: requestClip ? TimeRangeSeconds(start: 30, end: 45) : nil,
            pickedImageIndices: nil
        )

        // Wait for task completion via GRDB polling (bounded 15s timeout for Simulator software H.264 encode + mux).
        var completed: DownloadTaskRecord?
        var lastObserved: DownloadTaskRecord?
        for _ in 0..<300 {
            if let current = try await store.fetchTask(id: enqueued.id) {
                lastObserved = current
                if current.status == .done || current.status == .failed || current.status == .paused {
                    completed = current
                    break
                }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let finalRecord = try XCTUnwrap(
            completed,
            "Task did not finish within timeout (lastStatus=\(lastObserved?.status.rawValue ?? "nil"), error=\(lastObserved?.errorMessage ?? "none"))"
        )
        XCTAssertEqual(finalRecord.status, .done, "Expected .done, error=\(finalRecord.errorMessage ?? "none")")
        let savedURI = try XCTUnwrap(finalRecord.savedURI)
        XCTAssertTrue(savedURI.hasPrefix("file://"), "Expected file URI for .files destination, got \(savedURI)")

        let savedURL = try XCTUnwrap(URL(string: savedURI))
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedURL.path))

        let lookup = DanmakuFileLookup(paths: paths, saver: mediaSaver)
        let stem = savedURL.deletingPathExtension().lastPathComponent
        let xml = try XCTUnwrap(lookup.liveURL(stem: stem, history: nil, assetURI: savedURI))
        XCTAssertNotEqual(xml, previous)
        XCTAssertEqual(try Data(contentsOf: previous), Data("previous".utf8))
        let layout = try DanmakuLayoutParser.parseXML(data: Data(contentsOf: xml), videoWidth: 640, videoHeight: 360)
        XCTAssertEqual(layout.items.map(\.startTime), requestClip ? [2] : [10, 32, 45])
        XCTAssertNil(lookup.liveURL(stem: stem + " [弹幕版] (2)", history: nil, assetURI: savedURI))
        let history = HistoryItem(id: 1, title: media.title, platform: "B站", sourceURL: media.sourceURL,
                                  savedURI: savedURI, sizeBytes: 1, quality: "1080P 弹幕版")
        XCTAssertNil(lookup.liveURL(stem: stem, history: history, assetURI: savedURI))
        if failBurn { XCTAssertTrue(finalRecord.note?.contains("弹幕版生成失败") == true) }
        if requestClip {
            let duration = try await AVURLAsset(url: savedURL).load(.duration)
            XCTAssertEqual(duration.seconds, 15, accuracy: 0.25)
        }
        if exportClip { return }

        // Verify merged MP4 has both video and audio tracks and is playable.
        let info = try await muxer.inspectMedia(at: savedURL)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.width, 160)
        XCTAssertEqual(info.height, 96)
        XCTAssertFalse(info.videoCodecFourCC.isEmpty)
        XCTAssertFalse(info.audioCodecFourCC.isEmpty)
        XCTAssertGreaterThan(info.durationSeconds, 0.5)

        // Work directory should be cleaned up on completion.
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalRecord.workDirectory))
    }

    func testBackgroundTransferReconcileChunksMatchesOriginalSHA256() async throws {
        let tempRoot = try makeTempDirectory(prefix: "e2e-bg-sha256")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let mockRuntime = HandoffMockPythonRuntime()
        let bgTransfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: mockRuntime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: NoopNotifier(),
            paths: paths
        )

        // Create deterministic 512 KB source payload split across 4 segments:
        // Segment 0 [0, 128K) already downloaded in foreground;
        // Segments 1..3 [128K, 512K) downloaded as background URLSession chunks.
        let totalSize = 512 * 1024
        var originalBytes = Data(count: totalSize)
        originalBytes.withUnsafeMutableBytes { rawBuf in
            let ptr = rawBuf.bindMemory(to: UInt8.self)
            for i in 0..<totalSize {
                ptr[i] = UInt8((i &* 31 &+ (i >> 8)) & 0xFF)
            }
        }
        let expectedSHA256 = SHA256.hash(data: originalBytes).map { String(format: "%02x", $0) }.joined()

        let taskID = "bg-sha256-task"
        let workDir = paths.workDirectory(forTaskID: taskID)
        let bgDir = workDir.appendingPathComponent("bg", isDirectory: true)
        try FileManager.default.createDirectory(at: bgDir, withIntermediateDirectories: true)

        let taskRecord = DownloadTaskRecord(
            id: taskID,
            title: "后台拼回校验",
            platform: "测试",
            optionLabel: "1080P",
            status: .paused,
            workDirectory: workDir.path,
            totalBytes: Int64(totalSize)
        )
        try await store.upsertTask(taskRecord)

        let partURL = workDir.appendingPathComponent("stream.mp4.part")
        var partialData = Data(count: totalSize)
        partialData.replaceSubrange(0..<(128 * 1024), with: originalBytes.subdata(in: 0..<(128 * 1024)))
        try partialData.write(to: partURL)

        let chunkSize = 128 * 1024
        for idx in 1..<4 {
            let start = idx * chunkSize
            let end = start + chunkSize
            let chunkURL = bgDir.appendingPathComponent("chunk_\(idx).bin")
            try originalBytes.subdata(in: start..<end).write(to: chunkURL)

            try await store.insertChunks([
                BackgroundChunkRecord(
                    taskID: taskID,
                    streamIndex: 0,
                    partFilePath: partURL.path,
                    startOffset: Int64(start),
                    endOffset: Int64(end),
                    state: .completed,
                    localFilePath: chunkURL.path
                )
            ])
        }

        let reconciledCount = try await bgTransfer.reconcilePendingChunks(forTaskID: taskID)
        XCTAssertEqual(reconciledCount, 3)

        let reconstructed = try Data(contentsOf: partURL)
        let actualSHA256 = SHA256.hash(data: reconstructed).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(actualSHA256, expectedSHA256, "Reconciled .part SHA-256 must match original payload bit-for-bit")
        let importedCalls = await mockRuntime.importedRangeCount
        XCTAssertEqual(importedCalls, 3)
    }

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-int-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

// MARK: - Test Doubles

private final class SpyBackgroundTransfer: BackgroundTransfer, @unchecked Sendable {
    private let lock = NSLock()
    private var _identifiers: [String] = []
    private var _handoffBatches: [[String]] = []
    private var _expiredAtEntryValues: [Bool] = []
    var onHandoff: (@Sendable ((@Sendable () -> Bool)?) async -> Bool)?

    var receivedIdentifiers: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _identifiers
    }

    var handoffBatches: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return _handoffBatches
    }

    var expiredAtEntryValues: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return _expiredAtEntryValues
    }

    func beginContinuedProcessing(taskID: String, title: String) async {}
    func updateContinuedProgress(taskID: String, completedBytes: Int64, totalBytes: Int64) async {}
    func endContinuedProcessing(taskID: String, success: Bool) async {}
    func prepareHandoff(taskID: String) async throws -> [BackgroundChunkRange] { [] }

    func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) async {
        record(identifier)
        completionHandler()
    }

    func handleAppDidEnterBackground(
        activeTaskIDs: [String],
        isExpired: (@Sendable () -> Bool)?,
        onPauseTask: @escaping @Sendable (String) async -> Void
    ) async {
        let handler = lock.withLock {
            _handoffBatches.append(activeTaskIDs)
            return onHandoff
        }
        let expired = if let handler {
            await handler(isExpired)
        } else {
            isExpired?() ?? false
        }
        lock.withLock {
            _expiredAtEntryValues.append(expired)
        }
    }

    private func record(_ identifier: String) {
        lock.lock()
        _identifiers.append(identifier)
        lock.unlock()
    }

    func reconcilePendingChunks() async throws -> Int { 0 }
    func reconcilePendingChunks(forTaskID taskID: String) async throws -> Int { 0 }
}

private actor AsyncGate {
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

private actor HandoffMockPythonRuntime: PythonRuntime {
    private(set) var importedRangeCount = 0

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        if function == PythonBridgeFunction.handoffImport,
           let data = argsJSON.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ranges = obj["done_ranges"] as? [[String: Any]],
           let firstPath = ranges.first?["part_file_path"] as? String {
            importedRangeCount += ranges.count
            let completedPath = firstPath.hasSuffix(".part") ? String(firstPath.dropLast(5)) : firstPath
            let payload: [String: Any] = [
                "ok": true,
                "data": ["updatedFiles": 1, "completedFiles": [completedPath], "remainingBytes": 0]
            ]
            let encoded = try JSONSerialization.data(withJSONObject: payload)
            return String(decoding: encoded, as: UTF8.self)
        }
        return #"{"ok":true,"data":{}}"#
    }

    func cancelTask(taskID: String) async {}
    func cancelParse(cardID: String) async {}
    func applyPreferences(_ prefs: AppPreferences) async {}
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }
}

/// Synthetic `PythonRuntime` that writes valid H.264 MP4 + AAC M4A streams into `out_dir` on `download`.
private actor SyntheticDownloadPythonRuntime: PythonRuntime {
    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        guard [PythonBridgeFunction.download, PythonBridgeFunction.danmakuPrepare].contains(function),
              let data = argsJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outDirPath = obj["out_dir"] as? String else {
            return #"{"ok":true,"data":{}}"#
        }

        let outDir = URL(fileURLWithPath: outDirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        if function == PythonBridgeFunction.danmakuPrepare {
            let xml = outDir.appendingPathComponent("dm.xml")
            guard obj["key"] as? String == "ios:live-handle",
                  let start = obj["start"] as? Double, let end = obj["end"] as? Double else {
                return #"{"ok":true,"data":{"error":"expired handle"}}"#
            }
            let rows = [10.0, 32.0, 45.0].filter { end == 0 || (start..<end).contains($0) }
                .map { "<d p=\"\($0 - start),1,25,16777215\">sample</d>" }.joined()
            try Data("<i>\(rows)</i>".utf8).write(to: xml)
            let result = try JSONSerialization.data(withJSONObject: ["ok": true, "data": ["xml": xml.path, "layout": xml.path]])
            return String(decoding: result, as: UTF8.self)
        }
        let videoURL = outDir.appendingPathComponent("video.mp4")
        let audioURL = outDir.appendingPathComponent("audio.m4a")
        try await Self.writeSyntheticH264Video(to: videoURL, width: 160, height: 96, durationSeconds: 45.0, fps: 15)
        try await Self.writeSyntheticAACAudio(to: audioURL, durationSeconds: 45.0)

        let payload: [String: Any] = [
            "ok": true,
            "data": [
                "video_key": "BiliBili:BV123",
                "files": [videoURL.path, audioURL.path],
                "subs": [],
                "title": "端到端合并验证",
                "tag": "1080P",
                "index": 0,
                "ext": "mp4",
                "note": ""
            ]
        ]
        let outData = try JSONSerialization.data(withJSONObject: payload)
        return String(data: outData, encoding: .utf8) ?? "{}"
    }

    func cancelTask(taskID: String) async {}
    func cancelParse(cardID: String) async {}
    func applyPreferences(_ prefs: AppPreferences) async {}
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    private static func writeSyntheticH264Video(
        to url: URL,
        width: Int,
        height: Int,
        durationSeconds: Double,
        fps: Int32
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? MediaKitError.writerFailed("Synthetic H.264 startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = max(1, Int((durationSeconds * Double(fps)).rounded()))
        let queue = DispatchQueue(label: "ld.int.synth.video.\(UUID().uuidString)", qos: .utility)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            final class Cursor: @unchecked Sendable {
                var index = 0
                var finished = false
            }
            let cursor = Cursor()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData && !cursor.finished {
                    if cursor.index >= totalFrames {
                        cursor.finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    var pixelBuffer: CVPixelBuffer?
                    if let pool = adaptor.pixelBufferPool {
                        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
                    } else {
                        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
                    }
                    if let pb = pixelBuffer {
                        CVPixelBufferLockBaseAddress(pb, [])
                        if let base = CVPixelBufferGetBaseAddress(pb) {
                            memset(base, Int32((cursor.index * 17) % 255), CVPixelBufferGetBytesPerRow(pb) * height)
                        }
                        CVPixelBufferUnlockBaseAddress(pb, [])
                        _ = adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(cursor.index), timescale: fps))
                    }
                    cursor.index += 1
                }
            }
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? MediaKitError.writerFailed("Synthetic H.264 write failed")
        }
    }

    private static func writeSyntheticAACAudio(to url: URL, durationSeconds: Double) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let sampleRate: Double = 44_100
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? MediaKitError.writerFailed("Synthetic AAC startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let totalSamples = Int((sampleRate * durationSeconds).rounded())
        let chunkFrames = 1024
        let queue = DispatchQueue(label: "ld.int.synth.audio.\(UUID().uuidString)", qos: .utility)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            final class Cursor: @unchecked Sendable {
                var written = 0
                var finished = false
            }
            let cursor = Cursor()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData && !cursor.finished {
                    if cursor.written >= totalSamples {
                        cursor.finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    let count = min(chunkFrames, totalSamples - cursor.written)
                    if let sb = Self.makeStereoPCMSampleBuffer(
                        startSample: cursor.written,
                        frameCount: count,
                        sampleRate: sampleRate
                    ) {
                        _ = input.append(sb)
                    }
                    cursor.written += count
                }
            }
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? MediaKitError.writerFailed("Synthetic AAC write failed")
        }
    }

    private static func makeStereoPCMSampleBuffer(
        startSample: Int,
        frameCount: Int,
        sampleRate: Double
    ) -> CMSampleBuffer? {
        let channels: UInt32 = 2
        let bytesPerFrame = UInt32(MemoryLayout<Int16>.size) * channels
        var samples = [Int16](repeating: 0, count: frameCount * Int(channels))
        for i in 0..<frameCount {
            let t = Double(startSample + i) / sampleRate
            let val = Int16(sin(2.0 * .pi * 440.0 * t) * 8000.0)
            samples[i * 2] = val
            samples[i * 2 + 1] = val
        }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else { return nil }

        let byteLength = samples.count * MemoryLayout<Int16>.size
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLength,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else { return nil }

        let copyStatus = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteLength
            )
        }
        guard copyStatus == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: CMTime(value: CMTimeValue(startSample), timescale: CMTimeScale(sampleRate)),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }
        return sampleBuffer
    }
}
