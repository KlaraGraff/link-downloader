import CoreKit
import Foundation
import MediaKit
import Observation
import PanKit
import UIKit
import WebKit
import os

/// Dependency container holding protocol-typed services so SwiftUI views stay decoupled for Previews (PLAN.md §4).
@Observable
@MainActor
final class AppEnvironment {
    private nonisolated static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "Bootstrap")

    /// Compile-time distribution variant resolved from `LD_DISTRIBUTION` (`Config/Base.xcconfig` / `Config/TestFlight.xcconfig`).
    nonisolated static var distribution: DistributionVariant {
        #if LD_DISTRIBUTION_TESTFLIGHT
        return .testflight
        #else
        return .sideload
        #endif
    }

    let core: CoreServices
    let panEngine: any PanEngine
    let media: MediaServices
    let isPanEngineLive: Bool

    var themeMode: AppThemeMode = .system
    var oledDark: Bool = false
    var nickname: String = ""
    var avatarImageData: Data?
    var avatarImage: UIImage?

    var isEngineReady: Bool
    var startupErrorMessage: String?
    /// Set when the saved task list or the history could not be read; shown as a system alert.
    /// Stays set after the alert is closed, so its text doesn't change while it fades out.
    private(set) var launchProblem: LaunchProblem?
    private var isLaunchProblemPending = false
    var isOnboardingPresented = false
    /// Also true while the sheet slides away, which `isOnboardingPresented` is not.
    private var isOnboardingOnScreen = false
    /// The first-launch sheet or a failed delete can't be on screen with this alert; it waits, or iOS may drop it.
    var isLaunchProblemAlertPresented: Bool {
        isLaunchProblemPending && !isOnboardingOnScreen && !historyRemoval.isAlertOnScreen
    }
    var activeTaskCount: Int = 0
    var recentDownloads: [HistoryItem] = []
    var historyRemoval = HistoryRemovalState()
    var sections: [LibrarySection] = []
    var runtimeDiagnostics: RuntimeDiagnostics?
    var activeCaptcha: PanCaptchaChallenge?
    var isRefreshingCaptcha: Bool = false
    var isMeteredPromptPresented: Bool = false
    var meteredPausedCount: Int = 0
    var meteredRemainingBytes: Int64 = 0

    typealias IdleTimerSetter = @MainActor (Bool) -> Void
    typealias BackgroundTaskStarter = @MainActor (
        _ name: String,
        _ expirationHandler: @escaping @MainActor () -> Void
    ) -> UIBackgroundTaskIdentifier
    typealias BackgroundTaskEnder = @MainActor (UIBackgroundTaskIdentifier) -> Void

    private let onboardingDefaults: UserDefaults
    private let keychainStore: KeychainStore
    private let notifier: any NotificationDelivering
    private let panContinuedTracker: PanContinuedProgressTracker
    private let continuedProcessingDispatcher = SerialUtilityDispatcher()
    private let suppressOnboarding: Bool
    private let setIdleTimerDisabled: IdleTimerSetter
    private let beginBackgroundTask: BackgroundTaskStarter
    private let endBackgroundTask: BackgroundTaskEnder
    private var didBootstrap = false
    private let isStillInBackgroundFlag = AtomicBoolFlag(false)
    private var currentBackgroundCycleFlag: AtomicBoolFlag?
    /// Set while a return to the foreground is still taking downloads back. There can be more than one.
    private var foregroundReturns: [AtomicBoolFlag] = []
    private var didBeginBackgroundHandoffThisCycle = false
    private var backgroundCycleEpoch: Int = 0
    private var isInBackground: Bool {
        get { isStillInBackgroundFlag.current }
        set { isStillInBackgroundFlag.set(newValue) }
    }
    private var postProcessingTaskIDs: Set<String> = []
    private var finishingTaskIDs: Set<String> = []
    private var isIdleTimerDisabledForPostProcessing = false
    private var postProcessingBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var pausedPanForBackground = false
    private var needsPanLaunchReconciliation = false
    private var systemPausedPanIDs = Set<String>()
    private var declinedCellularPromptLocally = false
    private var queueEventsTask: Task<Void, Never>?
    private var panEventsTask: Task<Void, Never>?
    private var sidebarRefreshTask: Task<Void, Never>?
    private var pendingLibraryMetadataRefresh = false
    private var netGuardEventsTask: Task<Void, Never>?

    var usesSystemKeychain: Bool { keychainStore.usesSystemKeychainBacking }
    var usesInMemoryKeychain: Bool { keychainStore.usesInMemoryBacking }
    var usesStandardOnboardingDefaults: Bool { onboardingDefaults === UserDefaults.standard }

    /// Shared live instance used by both `AppDelegate` (BGTaskScheduler / background URLSession)
    /// and `LinkDownloaderApp` so background wakes reach the active transfer manager.
    /// Under XCTest, boots into a fresh temporary directory with an isolated UserDefaults suite
    /// and in-memory Keychain so the test host never reads or writes persistent app state.
    static let sharedLive: AppEnvironment = {
        switch AppLaunchMode.current {
        case .live:
            return AppEnvironment.live()
        case .uiTest:
            return LinkDownloaderApp.makeUITestIsolatedEnvironment()
        case .testHost:
            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("ld-testhost-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "io.github.klaragraff.linkdownloader.testhost.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName),
                  let preferences = UserDefaultsPreferencesStore(suiteName: suiteName) else {
                fatalError("Refusing to run XCTest with standard defaults")
            }

            // Integration tests share the process-wide CPython and Pan runtimes.
            // Keep queue, Photos, notifications and background work inside test doubles.
            let paths = StoragePaths.temporary(root: tempRoot)
            let keychain = KeychainStore.inMemory()
            let host = HostServicesImpl(
                keychainStore: keychain,
                pageFetcher: PageFetcher(makeDataStore: { .nonPersistent() }, makeProbeConfiguration: { .ephemeral })
            )
            let runtime = EmbeddedPythonRuntime(
                transport: CPythonHostTransport(),
                paths: paths,
                pythonHome: CPythonHostTransport.defaultPythonHome(),
                hostServices: host
            )
            let pan = PanEngineSeam.make(
                paths: paths,
                keychainStore: keychain,
                muxer: AVFoundationMuxer(),
                appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.8.1"
            )
            let core = CoreServices(
                paths: paths,
                pythonRuntime: runtime,
                parseService: PythonParseService(runtime: runtime, hostServices: host),
                downloadQueue: FakeDownloadQueue(),
                progressStore: FakeProgressStore(),
                backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: FakeNetGuard(),
                mediaSaver: FakeMediaSaver(),
                library: FakeLibrary(),
                hostServices: host,
                helpService: PythonHelpService(runtime: runtime),
                preferencesStore: preferences
            )
            return AppEnvironment(
                core: core,
                panEngine: pan.engine,
                media: .preview,
                isPanEngineLive: pan.isLive,
                initiallyReady: false,
                keychainStore: keychain,
                notifier: NoopNotifier(),
                onboardingDefaults: defaults,
                setIdleTimerDisabled: { _ in },
                beginBackgroundTask: { _, _ in .invalid },
                endBackgroundTask: { _ in }
            )
        }
    }()

    init(
        core: CoreServices = .emptyPreview,
        panEngine: any PanEngine = FakePanEngine(),
        media: MediaServices = .preview,
        isPanEngineLive: Bool = false,
        initiallyReady: Bool = true,
        keychainStore: KeychainStore = KeychainStore.inMemory(),
        notifier: any NotificationDelivering = NoopNotifier(),
        onboardingDefaults: UserDefaults = .standard,
        suppressOnboarding: Bool = false,
        panContinuedProgressMinInterval: Duration = .seconds(1),
        setIdleTimerDisabled: @escaping IdleTimerSetter = { disabled in
            UIApplication.shared.isIdleTimerDisabled = disabled
        },
        beginBackgroundTask: @escaping BackgroundTaskStarter = { name, expirationHandler in
            UIApplication.shared.beginBackgroundTask(withName: name) {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        expirationHandler()
                    }
                } else {
                    Task { @MainActor in
                        expirationHandler()
                    }
                }
            }
        },
        endBackgroundTask: @escaping BackgroundTaskEnder = { taskID in
            UIApplication.shared.endBackgroundTask(taskID)
        }
    ) {
        self.core = core
        self.panEngine = panEngine
        self.media = media
        self.isPanEngineLive = isPanEngineLive
        self.isEngineReady = initiallyReady
        self.keychainStore = keychainStore
        self.notifier = notifier
        self.panContinuedTracker = PanContinuedProgressTracker(minInterval: panContinuedProgressMinInterval)
        self.onboardingDefaults = onboardingDefaults
        self.suppressOnboarding = suppressOnboarding
        self.setIdleTimerDisabled = setIdleTimerDisabled
        self.beginBackgroundTask = beginBackgroundTask
        self.endBackgroundTask = endBackgroundTask
        wireLiveContinuedProcessingHooks()
    }

    private func wireLiveContinuedProcessingHooks() {
        let transfer = core.backgroundTransfer
        let dispatcher = continuedProcessingDispatcher
        if let liveHostServices = core.hostServices as? HostServicesImpl {
            liveHostServices.setDownloadProgressObserver(minInterval: .seconds(1)) { taskID, completedBytes, totalBytes in
                dispatcher.enqueue {
                    await transfer.updateContinuedProgress(
                        taskID: taskID,
                        completedBytes: completedBytes,
                        totalBytes: totalBytes
                    )
                }
            }
        }
        if let liveTransfer = transfer as? LiveBackgroundTransfer {
            liveTransfer.setExternalContinuedExpirationHandler(prefix: "pan:") { [weak self] taskID in
                await self?.handlePanContinuedProcessingExpired(taskID: taskID)
            }
        }
    }

    func checkShouldPresentOnboarding() -> Bool {
        guard !suppressOnboarding else { return false }
        return OnboardingState.shouldShow(userDefaults: onboardingDefaults)
    }

    func markOnboardingShown() {
        OnboardingState.markShown(userDefaults: onboardingDefaults)
    }

    func presentOnboarding() {
        isOnboardingOnScreen = true
        isOnboardingPresented = true
    }

    func onboardingDidClose() {
        markOnboardingShown()
        isOnboardingOnScreen = false
    }

    /// Assembles all production services off-disk-blocking (heavy initialization runs in `bootstrapInBackgroundIfNeeded()`).
    static func live(
        paths: StoragePaths = .live(),
        pythonHome: String? = nil,
        keychainStore: KeychainStore = KeychainStore(),
        preferencesStore: any PreferencesStore = UserDefaultsPreferencesStore(),
        onboardingDefaults: UserDefaults = .standard
    ) -> AppEnvironment {
        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "2.8.1"
        let progressStore = LiveProgressStore()
        let notifier = LocalNotifier()
        let netGuard = LiveNetGuard(policy: .ask, startMonitor: true)

        let mediaCaps = VideoToolboxMediaCaps()
        let muxer = AVFoundationMuxer()
        let gifMaker = ImageIOGifMaker()
        let livePhotoWriter = PhotosLivePhotoWriter()
        let clipReader = AVAssetClipReader()
        let danmakuComposer = MetalDanmakuComposer()
        let panAssembly = PanEngineSeam.make(
            paths: paths,
            keychainStore: keychainStore,
            muxer: muxer,
            appVersion: appVersion
        )

        let mediaServices = MediaServices(
            muxer: muxer,
            tsRemuxer: panAssembly.tsRemuxer,
            mediaCaps: mediaCaps,
            gifMaker: gifMaker,
            livePhotoWriter: livePhotoWriter,
            clipReader: clipReader,
            danmakuComposer: danmakuComposer
        )

        let hostServices = HostServicesImpl(
            keychainStore: keychainStore,
            jsRunner: JSRunner(),
            pageFetcher: PageFetcher(),
            progressStore: progressStore,
            containerProbe: { codec, width, height, fps, isHDR in
                Self.containerString(
                    mediaCaps: mediaCaps,
                    codec: codec,
                    width: width,
                    height: height,
                    fps: fps,
                    isHDR: isHDR
                )
            },
            pictureEncoder: { PictureCompactor.encode($0, to: $1) }
        )

        let resolvedPythonHome = pythonHome ?? CPythonHostTransport.defaultPythonHome()
        let pythonRuntime = EmbeddedPythonRuntime(
            transport: CPythonHostTransport(),
            paths: paths,
            pythonHome: resolvedPythonHome,
            hostServices: hostServices
        )

        let parseService = PythonParseService(runtime: pythonRuntime, hostServices: hostServices)
        let authService = PythonAuthService(runtime: pythonRuntime)
        let coreUpdateService = PythonCoreUpdateService(
            runtime: pythonRuntime,
            hostServices: hostServices,
            allowsOnlineCoreUpdate: Self.distribution.allowsOnlineCoreUpdate
        )
        let helpService = PythonHelpService(runtime: pythonRuntime)
        let libraryService = PythonLibraryService(runtime: pythonRuntime, paths: paths)

        let mediaSaver = NativeMediaSaver(
            paths: paths,
            livePhotoSaver: { pair in
                let mediaPair = LivePhotoPair(
                    photoURL: pair.photoURL,
                    pairedVideoURL: pair.videoURL
                )
                do {
                    let committer = SystemPhotosLivePhotoCommitter(recordPlaceholder: NativeMediaSaver.recordPlaceholder)
                    return try await PhotosLivePhotoWriter(committer: committer).saveLivePhoto(mediaPair)
                } catch is SystemPhotosLivePhotoCommitter.MissingIdentifier {
                    throw MediaSaverError.photoCommitUncertain
                }
            }
        )

        let downloadStore: any DownloadStore = GRDBDownloadStore(lazyPaths: paths)

        let backgroundTransfer = LiveBackgroundTransfer(
            store: downloadStore,
            pythonRuntime: pythonRuntime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            paths: paths
        )

        let postProcessor = MediaPostProcessorFactory.make(
            media: mediaServices,
            pythonRuntime: pythonRuntime
        )

        let downloadQueue = LiveDownloadQueue(
            store: downloadStore,
            progressStore: progressStore,
            pythonRuntime: pythonRuntime,
            mediaSaver: mediaSaver,
            library: libraryService,
            backgroundTransfer: backgroundTransfer,
            netGuard: netGuard,
            preferencesStore: preferencesStore,
            paths: paths,
            postProcessor: postProcessor,
            notifier: notifier
        )

        let coreServices = CoreServices(
            paths: paths,
            pythonRuntime: pythonRuntime,
            parseService: parseService,
            downloadStore: downloadStore,
            downloadQueue: downloadQueue,
            progressStore: progressStore,
            backgroundTransfer: backgroundTransfer,
            netGuard: netGuard,
            mediaSaver: mediaSaver,
            library: libraryService,
            hostServices: hostServices,
            authService: authService,
            coreUpdateService: coreUpdateService,
            helpService: helpService,
            preferencesStore: preferencesStore
        )

        return AppEnvironment(
            core: coreServices,
            panEngine: panAssembly.engine,
            media: mediaServices,
            isPanEngineLive: panAssembly.isLive,
            initiallyReady: false,
            keychainStore: keychainStore,
            notifier: notifier,
            onboardingDefaults: onboardingDefaults
        )
    }

    /// The message about a lost task list or history comes back at every launch until the user confirms it.
    func showLaunchProblem(_ problem: LaunchProblem?) {
        launchProblem = problem
        isLaunchProblemPending = problem != nil
    }

    /// The alert is gone. iOS can also close it by itself, so this alone doesn't count as read.
    func hideLaunchProblem() {
        isLaunchProblemPending = false
    }

    /// The user tapped the button.
    @discardableResult
    func confirmLaunchProblem() -> Task<Void, Never>? {
        hideLaunchProblem()
        guard let problem = launchProblem else { return nil }
        let store = core.downloadStore as? GRDBDownloadStore
        let historyNotice = core.paths.pythonHistoryNotice
        return Task.detached(priority: .utility) {
            if problem.taskList == .damagedFileKept { await store?.acknowledgeDamagedFile() }
            if problem.historyLost { try? FileManager.default.removeItem(at: historyNotice) }
        }
    }

    /// Runs off the main thread after the first frame is presented (PLAN.md §6 / WO-08).
    /// Serial order: preferences -> pythonRuntime.start() -> downloadQueue.recoverAfterLaunch()
    /// -> panEngine.start() -> UI ready -> pythonRuntime.preload().
    func bootstrapInBackgroundIfNeeded() {
        guard !didBootstrap else { return }
        didBootstrap = true

        let coreServices = core
        let pan = panEngine
        let keychain = keychainStore

        Task { [weak self] in
            // 1. Load preferences & pre-decode avatar off main thread and sync appearance immediately.
            let initialPrefsAndAvatar = await Task.detached(priority: .userInitiated) {
                let prefs = await coreServices.preferencesStore.load()
                await coreServices.netGuard.setPolicy(prefs.meteredPolicy)
                let avatarPair: (Data?, UIImage?) = {
                    guard let filename = prefs.avatarFilename, !filename.isEmpty else { return (nil, nil) }
                    let avatarURL = coreServices.paths.applicationSupport
                        .appendingPathComponent("avatar", isDirectory: true)
                        .appendingPathComponent(filename)
                    guard let data = try? Data(contentsOf: avatarURL) else { return (nil, nil) }
                    let decoded = UIImage(data: data)
                    let prepared = decoded?.preparingForDisplay() ?? decoded
                    return (data, prepared)
                }()
                return (prefs, avatarPair.0, avatarPair.1)
            }.value

            if let self {
                self.applyPreferencesToUI(
                    initialPrefsAndAvatar.0,
                    avatarData: initialPrefsAndAvatar.1,
                    avatarImage: initialPrefsAndAvatar.2
                )
            }

            // 2. Serial core startup off the main thread:
            //    pythonRuntime.start() -> downloadQueue.recoverAfterLaunch() -> panEngine.start()
            let startupOutcome = await Task.detached(priority: .utility) {
                await MotionVideoFolder.removeLeftovers()
                PanEngineSeam.ensureKeychainSecretProvisioned(keychainStore: keychain)

                var startError: String?
                do {
                    try await coreServices.pythonRuntime.start()
                    await coreServices.pythonRuntime.applyPreferences(initialPrefsAndAvatar.0)
                } catch {
                    startError = error.localizedDescription
                    Self.logger.error("pythonRuntime.start() failed: \(error.localizedDescription, privacy: .public)")
                }

                let launchProblem = LaunchProblem(
                    taskList: await (coreServices.downloadStore as? GRDBDownloadStore)?.openProblem(),
                    historyLost: FileManager.default.fileExists(atPath: coreServices.paths.pythonHistoryNotice.path)
                )
                await coreServices.downloadQueue.recoverAfterLaunch()
                _ = try? await coreServices.backgroundTransfer.reconcilePendingChunks()

                do {
                    try await pan.start()
                } catch {
                    Self.logger.warning("panEngine.start() failed: \(error.localizedDescription, privacy: .public)")
                }

                let diag = await coreServices.pythonRuntime.diagnostics()
                let tasks = await coreServices.downloadQueue.tasks()
                let panTasks = (try? await pan.listTasks()) ?? []
                let recent = await coreServices.library.recentDownloads(limit: 12)
                let secs = await coreServices.library.sections().filter { !$0.isHidden }
                let active = tasks.filter(\.status.isActive).count + panTasks.filter(\.isActive).count
                return (diag, active, recent, secs, startError, tasks, panTasks, launchProblem)
            }.value

            guard let self else { return }
            self.runtimeDiagnostics = startupOutcome.0
            self.activeTaskCount = startupOutcome.1
            self.recentDownloads = startupOutcome.2
            self.sections = startupOutcome.3
            self.startupErrorMessage = startupOutcome.4
            self.showLaunchProblem(startupOutcome.7)
            self.applyQueueSnapshot(startupOutcome.5)
            self.syncPanContinuedProcessing(for: startupOutcome.6)
            self.isEngineReady = true
            self.startBackgroundEventObservers()
            await self.reconcilePanAfterLaunch()
            await self.checkPendingCaptchas()
            Self.logger.notice("Background bootstrap ready (python=\(startupOutcome.0.pythonVersion, privacy: .public), activeTasks=\(startupOutcome.1, privacy: .public))")

            // 3. Warm yt-dlp extractors after UI is ready without blocking interaction.
            let preloaded = await Task.detached(priority: .utility) {
                try? await coreServices.pythonRuntime.preload()
            }.value

            if let preloaded {
                self.runtimeDiagnostics = preloaded
                Self.logger.notice("Python preload completed in \(preloaded.preloadDurationMs, privacy: .public) ms (extractors=\(preloaded.extractorCount, privacy: .public))")
            }
        }
    }

    func refreshSidebarMetadata() {
        scheduleSidebarMetadataRefresh(includeLibrary: true, debounceNanoseconds: 0)
    }

    /// Coalesces rapid queue/pan task events (default 300 ms debounce), cancelling any superseded refresh,
    /// and skips Python SQLite `library` queries unless `includeLibrary` is needed (e.g. task completion or section change).
    func scheduleSidebarMetadataRefresh(
        includeLibrary: Bool,
        debounceNanoseconds: UInt64 = 300_000_000
    ) {
        if includeLibrary {
            pendingLibraryMetadataRefresh = true
        }
        sidebarRefreshTask?.cancel()

        let coreServices = core
        let pan = panEngine
        sidebarRefreshTask = Task { [weak self] in
            if debounceNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: debounceNanoseconds)
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            let shouldRefreshLibrary = self.pendingLibraryMetadataRefresh
            self.pendingLibraryMetadataRefresh = false

            let snapshot = await Task.detached(priority: .utility) {
                let tasks = await coreServices.downloadQueue.tasks()
                let panTasks = (try? await pan.listTasks()) ?? []
                let active = tasks.filter(\.status.isActive).count + panTasks.filter(\.isActive).count
                if shouldRefreshLibrary {
                    let recent = await coreServices.library.recentDownloads(limit: 12)
                    let secs = await coreServices.library.sections().filter { !$0.isHidden }
                    return (active, Optional(recent), Optional(secs))
                }
                return (active, Optional<[HistoryItem]>.none, Optional<[LibrarySection]>.none)
            }.value

            guard !Task.isCancelled else { return }
            if self.activeTaskCount != snapshot.0 {
                self.activeTaskCount = snapshot.0
            }
            if let recent = snapshot.1 {
                self.recentDownloads = recent
            }
            if let secs = snapshot.2 {
                self.sections = secs
            }
        }
    }

    func handleDidEnterBackground(assertion: BackgroundHandoffAssertion? = nil) {
        if didBeginBackgroundHandoffThisCycle {
            assertion?.end()
            return
        }
        didBeginBackgroundHandoffThisCycle = true
        isStillInBackgroundFlag.set(true)

        let handoffAssertion = assertion ?? makeLocalHandoffAssertion()
        let stillInBackgroundFlag = isStillInBackgroundFlag
        let cycleFlag = AtomicBoolFlag(true)
        currentBackgroundCycleFlag?.set(false)
        currentBackgroundCycleFlag = cycleFlag
        let isExpired: @Sendable () -> Bool = {
            handoffAssertion.isExpired || !stillInBackgroundFlag.current || !cycleFlag.current
        }

        if !postProcessingTaskIDs.isEmpty || !finishingTaskIDs.isEmpty {
            beginPostProcessingBackgroundTaskIfNeeded()
        }

        let coreServices = core
        let pan = panEngine
        let notifier = self.notifier
        let returns = foregroundReturns
        Task { [weak self] in
            defer { handoffAssertion.end() }
            let isReturning: @Sendable () -> Bool = { returns.contains(where: \.current) && !isExpired() }
            // Coming back may still be restarting downloads. Hand those over too instead of missing them,
            // but keep most of the background time for the handoff and the cloud-drive tasks.
            let limit = ContinuousClock.now + .seconds(3)
            while isReturning(), ContinuousClock.now < limit { try? await Task.sleep(for: .milliseconds(20)) }
            let handsOverAgain = isReturning()
            let (hasPostProcessing, pausedIDs) = await Task.detached(priority: .utility) {
                let videoTasks = await coreServices.downloadQueue.tasks()
                let hasPostProcessing = videoTasks.contains {
                    $0.status.isPostProcessing || $0.status == .finishing
                }
                await coreServices.downloadQueue.handOver(to: coreServices.backgroundTransfer, isExpired: isExpired)

                var pausedPan: [String] = []
                if !isExpired() {
                    let panTasks = (try? await pan.listTasks()) ?? []
                    let activePanTasks = panTasks.filter(\.isActive)
                    if activePanTasks.isEmpty && panTasks.contains(where: { $0.status == .failed && $0.retryAtMillis > 0 }) && !isExpired() {
                        pausedPan = (try? await pan.pauseForSystem()) ?? []
                    } else if !activePanTasks.isEmpty && !isExpired() {
                        let runningPanTasks = activePanTasks.filter { $0.status == .running }
                        let tasksRequiringTier1 = runningPanTasks.isEmpty ? activePanTasks : runningPanTasks
                        var allHostedByTier1 = true
                        for panTask in tasksRequiringTier1 {
                            if isExpired() {
                                allHostedByTier1 = false
                                break
                            }
                            let key = LiveProgressStore.panKey(for: panTask.id)
                            let isActive = await coreServices.backgroundTransfer.isContinuedProcessingActive(for: key)
                            if !isActive {
                                allHostedByTier1 = false
                                break
                            }
                        }
                        if !allHostedByTier1 && !isExpired() {
                            pausedPan = (try? await pan.pauseForSystem()) ?? []
                            if !pausedPan.isEmpty && !isExpired() {
                                await notifier.notifyBackgroundPaused(pausedCount: pausedPan.count)
                            }
                        }
                    }
                }
                return (hasPostProcessing, pausedPan)
            }.value
            guard let self else { return }
            if hasPostProcessing && self.isInBackground {
                self.beginPostProcessingBackgroundTaskIfNeeded()
            }
            self.systemPausedPanIDs.formUnion(pausedIDs)
            await self.resumePanIfAllowed()
            if handsOverAgain {
                // The slow return restarts downloads, also ones that were just handed over.
                while isReturning() { try? await Task.sleep(for: .milliseconds(20)) }
                await coreServices.downloadQueue.handOver(to: coreServices.backgroundTransfer, isExpired: isExpired)
            }
            // Last, so that a slow worker does not take the time of the other tasks.
            await coreServices.downloadQueue.waitForStops(until: isExpired)
        }
    }

    func handleDidBecomeActive() {
        isStillInBackgroundFlag.set(false)
        didBeginBackgroundHandoffThisCycle = false
        backgroundCycleEpoch += 1
        currentBackgroundCycleFlag?.set(false)
        currentBackgroundCycleFlag = nil
        endPostProcessingBackgroundTask()
        guard didBootstrap || isEngineReady else { return }
        pausedPanForBackground = false
        let coreServices = core

        let inProgress = AtomicBoolFlag(true)
        foregroundReturns = foregroundReturns.filter(\.current) + [inProgress]
        Task { [weak self] in
            await Task.detached(priority: .utility) {
                let reclaimedIDs = await coreServices.backgroundTransfer.reclaimAllToForeground()
                await coreServices.downloadQueue.reclaimFromBackground(taskIDs: reclaimedIDs)
                inProgress.set(false)
                _ = try? await coreServices.backgroundTransfer.reconcilePendingChunks()
            }.value
            await self?.resumePanIfAllowed()
            self?.refreshSidebarMetadata()
            await self?.checkPendingCaptchas()
        }
    }

    private func makeLocalHandoffAssertion() -> BackgroundHandoffAssertion {
        BackgroundHandoffAssertion.begin(
            name: AppDelegate.backgroundHandoffTaskName,
            beginTask: { name, onExpire in
                self.beginBackgroundTask(name) {
                    onExpire()
                }
            },
            endTask: self.endBackgroundTask
        )
    }

    func updateAvatar(data: Data?, predecodedImage: UIImage? = nil) {
        avatarImageData = data
        if let predecodedImage {
            avatarImage = predecodedImage
            return
        }
        guard let data else {
            avatarImage = nil
            return
        }
        Task { [weak self] in
            let prepared: UIImage? = await Task.detached(priority: .userInitiated) {
                let decoded = UIImage(data: data)
                return decoded?.preparingForDisplay() ?? decoded
            }.value
            guard let self, self.avatarImageData == data else { return }
            self.avatarImage = prepared
        }
    }

    // MARK: - Global Pan Captcha Handling (#27)

    func checkPendingCaptchas() async {
        if let list = try? await panEngine.pendingCaptchas() {
            activeCaptcha = list.first
        }
    }

    func submitCaptcha(code: String) async throws {
        guard let captcha = activeCaptcha else { return }
        try await panEngine.submitCaptcha(id: captcha.id, code: code.trimmingCharacters(in: .whitespacesAndNewlines))
        activeCaptcha = nil
        await checkPendingCaptchas()
    }

    func refreshCaptcha() async throws {
        guard let captcha = activeCaptcha else { return }
        isRefreshingCaptcha = true
        defer { isRefreshingCaptcha = false }
        try await panEngine.refreshCaptcha(id: captcha.id)
        await checkPendingCaptchas()
    }

    func cancelCaptcha(id explicitID: String? = nil) async throws {
        guard let captchaID = explicitID ?? activeCaptcha?.id else { return }
        if activeCaptcha?.id == captchaID {
            activeCaptcha = nil
        }
        try await panEngine.cancelCaptcha(id: captchaID)
        await checkPendingCaptchas()
    }

    // MARK: - Global Metered Network Guard (#42)

    // A new process has no local IDs. Only the queue knows which saved
    // pauses can be released. Keep this check pending while offline or held.
    func reconcilePanAfterLaunch() async {
        needsPanLaunchReconciliation = true
        await resumePanIfAllowed()
    }

    private var hasPanRecoveryWork: Bool {
        needsPanLaunchReconciliation || !systemPausedPanIDs.isEmpty
    }

    // Background and network holds overlap. The queue has the final say on
    // ownership, including user actions since the pause and cancellation races.
    private func resumePanIfAllowed() async {
        guard hasPanRecoveryWork, !isInBackground, !pausedPanForBackground else { return }
        guard await core.netGuard.canAutoResumeDownloads,
              !isInBackground, !pausedPanForBackground, hasPanRecoveryWork else { return }
        needsPanLaunchReconciliation = false
        let pending = systemPausedPanIDs
        systemPausedPanIDs.removeAll()
        do {
            try await panEngine.resumeSystemPaused()
        } catch {
            needsPanLaunchReconciliation = true
            systemPausedPanIDs.formUnion(pending)
        }
    }

    func handleNetworkStateChange(_ state: NetworkPathState) async {
        let policy = await core.netGuard.policy
        switch state {
        case .cellular, .constrained:
            guard policy != .allow else {
                await resumePanIfAllowed()
                return
            }
            let videoTasks = await core.downloadQueue.tasks()
            let panTasks = (try? await panEngine.listTasks()) ?? []
            let activeVideoCount = videoTasks.filter {
                $0.status == .queued || $0.status == .running || $0.status == .backgroundDownloading
            }.count
            let activePanCount = panTasks.filter(\.isActive).count
            let heldVideoCount = videoTasks.filter(\.heldByNetwork).count

            if activeVideoCount > 0 {
                await core.downloadQueue.pauseAll(reason: .meteredNetwork)
            }
            if activePanCount > 0 || panTasks.contains(where: { $0.status == .failed && $0.retryAtMillis > 0 }) {
                systemPausedPanIDs.formUnion((try? await panEngine.pauseForSystem()) ?? [])
                await resumePanIfAllowed()
            }

            let totalAffected = max(activeVideoCount, heldVideoCount) + activePanCount
            if policy == .ask && totalAffected > 0 {
                await presentMeteredPrompt(pausedCount: totalAffected, force: false)
            }
            if activeVideoCount > 0 || activePanCount > 0 {
                refreshSidebarMetadata()
            }

        case .wifi:
            declinedCellularPromptLocally = false
            isMeteredPromptPresented = false
            meteredPausedCount = 0
            meteredRemainingBytes = 0
            let videoTasks = await core.downloadQueue.tasks()
            let hasHeldVideo = videoTasks.contains(where: \.heldByNetwork)
            if hasHeldVideo {
                await core.downloadQueue.resumeHeldByNetwork()
            }
            await resumePanIfAllowed()
            if hasHeldVideo {
                refreshSidebarMetadata()
            }

        case .offline:
            break
        }
    }

    func presentMeteredPrompt(
        pausedCount: Int = 0,
        remainingBytes: Int64? = nil,
        force: Bool = false
    ) async {
        // Never prompt about mobile data while on Wi-Fi or offline (including stale async events).
        let currentState = await core.netGuard.currentState()
        guard currentState == .cellular || currentState == .constrained else {
            isMeteredPromptPresented = false
            return
        }
        if !force {
            let policy = await core.netGuard.policy
            guard policy == .ask else { return }
            let guardDeclined = await core.netGuard.hasDeclinedCellularPrompt
            guard !(declinedCellularPromptLocally || guardDeclined) else { return }
        }
        let videoTasks = await core.downloadQueue.tasks()
        let panTasks = (try? await panEngine.listTasks()) ?? []
        let heldVideoCount = videoTasks.filter(\.heldByNetwork).count
        let pausedPanCount = panTasks.filter { systemPausedPanIDs.contains($0.id) && $0.status == .paused }.count
        let computedCount = heldVideoCount + pausedPanCount
        let computedRemaining: Int64 = {
            if let remainingBytes { return remainingBytes }
            let videoRem = videoTasks
                .filter { $0.heldByNetwork || $0.status == .paused }
                .reduce(Int64(0)) { sum, task in
                    guard let total = task.totalBytes, total > task.downloadedBytes else { return sum }
                    return sum + (total - task.downloadedBytes)
                }
            let panRem = panTasks
                .filter { $0.status == .paused && (force || systemPausedPanIDs.contains($0.id)) }
                .reduce(Int64(0)) { sum, task in
                    guard task.totalBytes > task.downloadedBytes else { return sum }
                    return sum + (task.totalBytes - task.downloadedBytes)
                }
            return videoRem + panRem
        }()

        let effectiveCount = max(pausedCount, computedCount)
        guard force || effectiveCount > 0 else { return }
        meteredPausedCount = effectiveCount
        meteredRemainingBytes = computedRemaining
        isMeteredPromptPresented = true
    }

    func allowCellularAndResumeAll() async {
        declinedCellularPromptLocally = false
        await core.netGuard.clearCellularDeclined()
        await core.netGuard.setPolicy(.allow)
        await core.downloadQueue.resumeHeldByNetwork()
        let videoTasks = await core.downloadQueue.tasks()
        for task in videoTasks where task.status == .paused {
            await core.downloadQueue.resume(taskID: task.id, bypassMeteredGuard: true)
        }
        // The user explicitly chose to resume all, including manual pauses.
        try? await panEngine.resumeAll()
        systemPausedPanIDs.removeAll()
        isMeteredPromptPresented = false
        meteredPausedCount = 0
        meteredRemainingBytes = 0
        refreshSidebarMetadata()
    }

    func waitForWiFi() async {
        isMeteredPromptPresented = false
        declinedCellularPromptLocally = true
        await core.netGuard.recordCellularDeclined()
        let videoTasks = await core.downloadQueue.tasks()
        if videoTasks.contains(where: {
            $0.status == .queued || $0.status == .running || $0.status == .backgroundDownloading
        }) {
            await core.downloadQueue.pauseAll(reason: .meteredNetwork)
        }
        let panTasks = (try? await panEngine.listTasks()) ?? []
        if panTasks.contains(where: { $0.isActive || ($0.status == .failed && $0.retryAtMillis > 0) }) {
            systemPausedPanIDs.formUnion((try? await panEngine.pauseForSystem()) ?? [])
            await resumePanIfAllowed()
        }
        refreshSidebarMetadata()
    }

    private func applyPreferencesToUI(_ prefs: AppPreferences, avatarData: Data?, avatarImage: UIImage?) {
        if let mode = AppThemeMode(rawValue: prefs.themeRawValue) {
            themeMode = mode
        }
        oledDark = prefs.oledDark
        nickname = prefs.nickname
        avatarImageData = avatarData
        self.avatarImage = avatarImage
    }

    func startBackgroundEventObservers() {
        if queueEventsTask == nil {
            let queue = core.downloadQueue
            queueEventsTask = Task.detached(priority: .userInitiated) { [weak self] in
                let stream = await queue.events()
                for await event in stream {
                    if Task.isCancelled { break }
                    switch event {
                    case .taskCompleted(let record, _):
                        await MainActor.run { [weak self] in
                            self?.applyQueueTaskUpdate(record)
                            self?.scheduleSidebarMetadataRefresh(includeLibrary: true)
                        }
                    case .snapshot(let tasks):
                        await MainActor.run { [weak self] in
                            self?.applyQueueSnapshot(tasks)
                            self?.scheduleSidebarMetadataRefresh(includeLibrary: false)
                        }
                    case .taskUpdated(let record):
                        await MainActor.run { [weak self] in
                            self?.applyQueueTaskUpdate(record)
                            self?.scheduleSidebarMetadataRefresh(includeLibrary: false)
                        }
                    case .taskRemoved(let taskID):
                        await MainActor.run { [weak self] in
                            self?.applyQueueTaskRemoved(taskID)
                            self?.scheduleSidebarMetadataRefresh(includeLibrary: false)
                        }
                    case .meteredGuardTriggered(let pausedCount):
                        await self?.presentMeteredPrompt(pausedCount: pausedCount)
                    }
                }
            }
        }

        if netGuardEventsTask == nil {
            let netGuard = core.netGuard
            netGuardEventsTask = Task.detached(priority: .userInitiated) { [weak self] in
                let stream = await netGuard.stateStream()
                for await state in stream {
                    if Task.isCancelled { break }
                    await self?.handleNetworkStateChange(state)
                }
            }
        }

        if panEventsTask == nil {
            let transfer = core.backgroundTransfer
            let tracker = panContinuedTracker
            let dispatcher = continuedProcessingDispatcher
            panEventsTask = PanEngineSeam.startEventRelay(
                panEngine: panEngine,
                progressStore: core.progressStore,
                onTasksChanged: { [weak self] tasks in
                    Self.dispatchPanContinuedLifecycleUpdates(
                        tasks: tasks,
                        tracker: tracker,
                        backgroundTransfer: transfer,
                        dispatcher: dispatcher
                    )
                    let includesCompletion = tasks.contains { $0.status == .done }
                    Task { @MainActor [weak self] in
                        self?.scheduleSidebarMetadataRefresh(includeLibrary: includesCompletion)
                    }
                },
                onCaptchaAsked: { [weak self] in
                    Task { @MainActor [weak self] in
                        await self?.checkPendingCaptchas()
                    }
                },
                onProgressBatch: { items in
                    let throttled = tracker.filterProgressBatch(items)
                    guard !throttled.isEmpty else { return }
                    dispatcher.enqueue {
                        for item in throttled {
                            await transfer.updateContinuedProgress(
                                taskID: LiveProgressStore.panKey(for: item.taskID),
                                completedBytes: item.downloadedBytes,
                                totalBytes: item.totalBytes
                            )
                        }
                    }
                },
                onTasksRemoved: { removedIDs in
                    let toEnd = tracker.removeTasks(removedIDs)
                    guard !toEnd.isEmpty else { return }
                    dispatcher.enqueue {
                        for panID in toEnd {
                            await transfer.endContinuedProcessing(
                                taskID: LiveProgressStore.panKey(for: panID),
                                success: false
                            )
                        }
                    }
                }
            )
        }
    }

    // MARK: - Pan Tier 1 (BGContinuedProcessingTask) Coordination

    private func syncPanContinuedProcessing(for tasks: [PanTask]) {
        Self.dispatchPanContinuedLifecycleUpdates(
            tasks: tasks,
            tracker: panContinuedTracker,
            backgroundTransfer: core.backgroundTransfer,
            dispatcher: continuedProcessingDispatcher
        )
    }

    private nonisolated static func dispatchPanContinuedLifecycleUpdates(
        tasks: [PanTask],
        tracker: PanContinuedProgressTracker,
        backgroundTransfer: any BackgroundTransfer,
        dispatcher: SerialUtilityDispatcher
    ) {
        let delta = tracker.reconcileTasks(tasks)
        guard !delta.toBegin.isEmpty || !delta.toEnd.isEmpty else { return }
        dispatcher.enqueue {
            for item in delta.toBegin {
                await backgroundTransfer.beginContinuedProcessing(
                    taskID: LiveProgressStore.panKey(for: item.panID),
                    title: item.title
                )
            }
            for item in delta.toEnd {
                await backgroundTransfer.endContinuedProcessing(
                    taskID: LiveProgressStore.panKey(for: item.panID),
                    success: item.success
                )
            }
        }
    }

    /// Graceful fallback invoked when an iOS 26 `BGContinuedProcessingTask` for a `"pan:<id>"` task expires.
    nonisolated func handlePanContinuedProcessingExpired(taskID: String) async {
        let panID = taskID.hasPrefix("pan:") ? String(taskID.dropFirst(4)) : taskID
        let (tracker, pan, notifier) = await MainActor.run {
            (self.panContinuedTracker, self.panEngine, self.notifier)
        }
        tracker.markEnded(panID: panID)

        let pauseEpoch: Int? = await MainActor.run {
            if self.pausedPanForBackground {
                return nil
            }
            self.pausedPanForBackground = true
            return self.backgroundCycleEpoch
        }
        guard let pauseEpoch else { return }

        let ids = (try? await pan.pauseForSystem()) ?? []
        await MainActor.run {
            self.systemPausedPanIDs.formUnion(ids)
            if self.backgroundCycleEpoch == pauseEpoch && ids.isEmpty {
                self.pausedPanForBackground = false
            }
        }
        if !ids.isEmpty {
            await notifier.notifyBackgroundPaused(pausedCount: ids.count)
        }
        await resumePanIfAllowed()
    }

    // MARK: - Post-Processing Idle Timer & Background Grace Period

    private func applyQueueSnapshot(_ tasks: [DownloadTaskRecord]) {
        postProcessingTaskIDs = Set(tasks.filter(\.status.isPostProcessing).map(\.id))
        finishingTaskIDs = Set(tasks.filter { $0.status == .finishing }.map(\.id))
        syncPostProcessingRuntimeState()
    }

    private func applyQueueTaskUpdate(_ record: DownloadTaskRecord) {
        if record.status.isPostProcessing {
            postProcessingTaskIDs.insert(record.id)
        } else {
            postProcessingTaskIDs.remove(record.id)
        }
        if record.status == .finishing {
            finishingTaskIDs.insert(record.id)
        } else {
            finishingTaskIDs.remove(record.id)
        }
        syncPostProcessingRuntimeState()
    }

    private func applyQueueTaskRemoved(_ taskID: String) {
        postProcessingTaskIDs.remove(taskID)
        finishingTaskIDs.remove(taskID)
        syncPostProcessingRuntimeState()
    }

    private func syncPostProcessingRuntimeState() {
        let shouldDisableIdleTimer = !postProcessingTaskIDs.isEmpty
        if shouldDisableIdleTimer != isIdleTimerDisabledForPostProcessing {
            isIdleTimerDisabledForPostProcessing = shouldDisableIdleTimer
            setIdleTimerDisabled(shouldDisableIdleTimer)
        }
        if postProcessingTaskIDs.isEmpty && finishingTaskIDs.isEmpty {
            endPostProcessingBackgroundTask()
        }
    }

    private func beginPostProcessingBackgroundTaskIfNeeded() {
        guard postProcessingBackgroundTaskID == .invalid else { return }
        postProcessingBackgroundTaskID = beginBackgroundTask("LinkDownloader.PostProcessing") { [weak self] in
            self?.handlePostProcessingBackgroundTaskExpired()
        }
    }

    private func handlePostProcessingBackgroundTaskExpired() {
        guard isInBackground, postProcessingBackgroundTaskID != .invalid else {
            endPostProcessingBackgroundTask()
            return
        }
        let coreServices = core
        Task { @MainActor [weak self] in
            let tasks = await coreServices.downloadQueue.tasks()
            for task in tasks where task.status.isPostProcessing {
                await coreServices.downloadQueue.pause(taskID: task.id, reason: .backgroundSuspended)
            }
            self?.endPostProcessingBackgroundTask()
        }
    }

    private func endPostProcessingBackgroundTask() {
        let taskID = postProcessingBackgroundTaskID
        guard taskID != .invalid else { return }
        postProcessingBackgroundTaskID = .invalid
        endBackgroundTask(taskID)
    }

    private nonisolated static func containerString(
        mediaCaps: VideoToolboxMediaCaps,
        codec: String,
        width: Int,
        height: Int,
        fps: Double,
        isHDR: Bool
    ) -> String {
        let normalized = codec.lowercased()
        let videoCodec: VideoCodec?
        switch normalized {
        case "h264", "avc", "avc1":
            videoCodec = .h264
        case "h265", "hevc", "hev1", "hvc1":
            videoCodec = .h265
        case "av1", "av01":
            videoCodec = .av1
        case "vp9", "vp09":
            videoCodec = .vp9
        default:
            videoCodec = nil
        }
        guard let videoCodec else { return "" }
        return mediaCaps.container(
            for: videoCodec,
            width: width,
            height: height,
            fps: fps,
            isHDR: isHDR
        ) ?? ""
    }

    static var preview: AppEnvironment {
        AppEnvironment(
            core: .populatedPreview,
            panEngine: FakePanEngine(),
            media: .preview,
            isPanEngineLive: false,
            initiallyReady: true,
            suppressOnboarding: true
        )
    }

    static var emptyPreview: AppEnvironment {
        AppEnvironment(
            core: .emptyPreview,
            panEngine: FakePanEngine(),
            media: .preview,
            isPanEngineLive: false,
            initiallyReady: true,
            suppressOnboarding: true
        )
    }
}

private final class AtomicBoolFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool) {
        self.value = initial
    }

    var current: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private final class PanContinuedProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let minInterval: Duration
    private let clock = ContinuousClock()
    private var activePanIDs: Set<String> = []
    private var lastEmitByPanID: [String: ContinuousClock.Instant] = [:]

    init(minInterval: Duration = .seconds(1)) {
        self.minInterval = max(.zero, minInterval)
    }

    func reconcileTasks(_ tasks: [PanTask]) -> (toBegin: [(panID: String, title: String)], toEnd: [(panID: String, success: Bool)]) {
        lock.lock()
        defer { lock.unlock() }

        var toBegin: [(panID: String, title: String)] = []
        var toEnd: [(panID: String, success: Bool)] = []
        for task in tasks {
            switch task.status {
            case .running:
                if activePanIDs.insert(task.id).inserted {
                    toBegin.append((panID: task.id, title: task.name))
                }
            case .completed, .paused, .failed:
                if activePanIDs.remove(task.id) != nil {
                    lastEmitByPanID.removeValue(forKey: task.id)
                    toEnd.append((panID: task.id, success: task.status == .completed))
                }
            case .queued:
                break
            }
        }
        return (toBegin, toEnd)
    }

    func removeTasks(_ panIDs: [String]) -> [String] {
        lock.lock()
        defer { lock.unlock() }

        var removedActive: [String] = []
        for panID in panIDs {
            lastEmitByPanID.removeValue(forKey: panID)
            if activePanIDs.remove(panID) != nil {
                removedActive.append(panID)
            }
        }
        return removedActive
    }

    func markEnded(panID: String) {
        lock.lock()
        activePanIDs.remove(panID)
        lastEmitByPanID.removeValue(forKey: panID)
        lock.unlock()
    }

    func filterProgressBatch(_ items: [PanProgressUpdate]) -> [PanProgressUpdate] {
        guard !items.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }

        let now = clock.now
        var forward: [PanProgressUpdate] = []
        for item in items where !item.taskID.isEmpty {
            let isComplete = item.totalBytes > 0 && item.downloadedBytes >= item.totalBytes
            if isComplete {
                lastEmitByPanID.removeValue(forKey: item.taskID)
                forward.append(item)
                continue
            }
            let canEmit: Bool
            if minInterval <= .zero {
                canEmit = true
            } else if let last = lastEmitByPanID[item.taskID] {
                canEmit = (now - last) >= minInterval
            } else {
                canEmit = true
            }
            if canEmit {
                lastEmitByPanID[item.taskID] = now
                forward.append(item)
            }
        }
        if lastEmitByPanID.count > 64 {
            let staleCutoff = max(minInterval * 60, .seconds(300))
            lastEmitByPanID = lastEmitByPanID.filter { (now - $0.value) < staleCutoff }
        }
        return forward
    }
}

private final class SerialUtilityDispatcher: @unchecked Sendable {
    private let continuation: AsyncStream<@Sendable () async -> Void>.Continuation
    private let worker: Task<Void, Never>

    init() {
        var captured: AsyncStream<@Sendable () async -> Void>.Continuation!
        let stream = AsyncStream<@Sendable () async -> Void> { captured = $0 }
        self.continuation = captured
        self.worker = Task.detached(priority: .utility) {
            for await operation in stream {
                await operation()
            }
        }
    }

    func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        continuation.yield(operation)
    }

    deinit {
        continuation.finish()
        worker.cancel()
    }
}
