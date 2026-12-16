import CoreKit
import Foundation
import MediaKit
import Observation
import PanKit
import UIKit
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
    var activeTaskCount: Int = 0
    var recentDownloads: [HistoryItem] = []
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
    private let suppressOnboarding: Bool
    private let setIdleTimerDisabled: IdleTimerSetter
    private let beginBackgroundTask: BackgroundTaskStarter
    private let endBackgroundTask: BackgroundTaskEnder
    private var didBootstrap = false
    private let isStillInBackgroundFlag = AtomicBoolFlag(false)
    private var currentBackgroundCycleFlag: AtomicBoolFlag?
    private var didBeginBackgroundHandoffThisCycle = false
    private var isInBackground: Bool {
        get { isStillInBackgroundFlag.current }
        set { isStillInBackgroundFlag.set(newValue) }
    }
    private var postProcessingTaskIDs: Set<String> = []
    private var finishingTaskIDs: Set<String> = []
    private var isIdleTimerDisabledForPostProcessing = false
    private var postProcessingBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var pausedPanForBackground = false
    private var pausedPanForMeteredNetwork = false
    private var queueEventsTask: Task<Void, Never>?
    private var panEventsTask: Task<Void, Never>?
    private var sidebarRefreshTask: Task<Void, Never>?
    private var pendingLibraryMetadataRefresh = false
    private var netGuardEventsTask: Task<Void, Never>?

    var usesInMemoryKeychain: Bool { keychainStore.usesInMemoryBacking }
    var usesStandardOnboardingDefaults: Bool { onboardingDefaults === UserDefaults.standard }

    /// Shared live instance used by both `AppDelegate` (BGTaskScheduler / background URLSession)
    /// and `LinkDownloaderApp` so background wakes reach the active transfer manager.
    /// Under XCTest, boots into a fresh temporary directory with an isolated UserDefaults suite
    /// and in-memory Keychain so the test host never reads or writes persistent app state.
    static let sharedLive: AppEnvironment = {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("ld-testhost-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "io.github.klaragraff.linkdownloader.testhost.\(UUID().uuidString)"
            let isolatedDefaults = UserDefaults(suiteName: suiteName) ?? .standard
            let prefsStore: any PreferencesStore = UserDefaultsPreferencesStore(suiteName: suiteName)
                ?? UserDefaultsPreferencesStore.inMemory()
            return AppEnvironment.live(
                paths: .temporary(root: tempRoot),
                keychainStore: KeychainStore(inMemoryKeyData: nil),
                preferencesStore: prefsStore,
                onboardingDefaults: isolatedDefaults
            )
        }
        return AppEnvironment.live()
    }()

    init(
        core: CoreServices = .emptyPreview,
        panEngine: any PanEngine = FakePanEngine(),
        media: MediaServices = .preview,
        isPanEngineLive: Bool = false,
        initiallyReady: Bool = true,
        keychainStore: KeychainStore = KeychainStore(inMemoryKeyData: nil),
        onboardingDefaults: UserDefaults = .standard,
        suppressOnboarding: Bool = false,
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
        self.onboardingDefaults = onboardingDefaults
        self.suppressOnboarding = suppressOnboarding
        self.setIdleTimerDisabled = setIdleTimerDisabled
        self.beginBackgroundTask = beginBackgroundTask
        self.endBackgroundTask = endBackgroundTask
    }

    func checkShouldPresentOnboarding() -> Bool {
        guard !suppressOnboarding else { return false }
        return OnboardingState.shouldShow(userDefaults: onboardingDefaults)
    }

    func markOnboardingShown() {
        OnboardingState.markShown(userDefaults: onboardingDefaults)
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
            }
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
        let libraryService = PythonLibraryService(runtime: pythonRuntime)

        let mediaSaver = NativeMediaSaver(
            paths: paths,
            livePhotoSaver: { pair in
                let mediaPair = LivePhotoPair(
                    photoURL: pair.photoURL,
                    pairedVideoURL: pair.videoURL
                )
                return try await livePhotoWriter.saveLivePhoto(mediaPair)
            }
        )

        let downloadStore: any DownloadStore = GRDBDownloadStore(
            lazyPaths: paths,
            fallbackToInMemoryOnFailure: true
        )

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

        backgroundTransfer.setTier3PauseHandler { taskID in
            await downloadQueue.pause(taskID: taskID, reason: .backgroundSuspended)
        }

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
            onboardingDefaults: onboardingDefaults
        )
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
                PanEngineSeam.ensureKeychainSecretProvisioned(keychainStore: keychain)

                var startError: String?
                do {
                    try await coreServices.pythonRuntime.start()
                    await coreServices.pythonRuntime.applyPreferences(initialPrefsAndAvatar.0)
                } catch {
                    startError = error.localizedDescription
                    Self.logger.error("pythonRuntime.start() failed: \(error.localizedDescription, privacy: .public)")
                }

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
                return (diag, active, recent, secs, startError, tasks)
            }.value

            guard let self else { return }
            self.runtimeDiagnostics = startupOutcome.0
            self.activeTaskCount = startupOutcome.1
            self.recentDownloads = startupOutcome.2
            self.sections = startupOutcome.3
            self.startupErrorMessage = startupOutcome.4
            self.applyQueueSnapshot(startupOutcome.5)
            self.isEngineReady = true
            self.startBackgroundEventObservers()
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
        Task { [weak self] in
            defer { handoffAssertion.end() }
            let (hasPostProcessing, didPausePan) = await Task.detached(priority: .utility) {
                let videoTasks = await coreServices.downloadQueue.tasks()
                let hasPostProcessing = videoTasks.contains {
                    $0.status.isPostProcessing || $0.status == .finishing
                }
                // Do not hand off post-processing/saving tasks (which would cancel them) or tasks
                // already transferring in background URLSession (`.backgroundDownloading`).
                let handoffCandidateIDs = videoTasks
                    .filter {
                        $0.status.isActive
                            && $0.status != .backgroundDownloading
                            && !$0.status.isPostProcessing
                            && $0.status != .finishing
                    }
                    .map(\.id)
                if !handoffCandidateIDs.isEmpty && !isExpired() {
                    await coreServices.backgroundTransfer.handleAppDidEnterBackground(
                        activeTaskIDs: handoffCandidateIDs,
                        isExpired: isExpired
                    ) { taskID in
                        await coreServices.downloadQueue.pause(taskID: taskID, reason: .backgroundSuspended)
                    }
                }

                var pausedPan = false
                if !isExpired() {
                    let panTasks = (try? await pan.listTasks()) ?? []
                    let hasActivePan = panTasks.contains(where: \.isActive)
                    if hasActivePan && !isExpired() {
                        try? await pan.pauseAll()
                        pausedPan = true
                    }
                }
                return (hasPostProcessing, pausedPan)
            }.value
            guard let self else { return }
            if hasPostProcessing && self.isInBackground {
                self.beginPostProcessingBackgroundTaskIfNeeded()
            }
            if didPausePan {
                if self.isInBackground {
                    self.pausedPanForBackground = true
                } else {
                    Task.detached(priority: .utility) {
                        try? await pan.resumeAll()
                    }
                }
            }
        }
    }

    func handleDidBecomeActive() {
        isStillInBackgroundFlag.set(false)
        didBeginBackgroundHandoffThisCycle = false
        currentBackgroundCycleFlag?.set(false)
        currentBackgroundCycleFlag = nil
        endPostProcessingBackgroundTask()
        guard didBootstrap || isEngineReady else { return }
        let shouldResumePan = pausedPanForBackground
        pausedPanForBackground = false
        let coreServices = core
        let pan = panEngine

        Task { [weak self] in
            await Task.detached(priority: .utility) {
                let reclaimedIDs = await coreServices.backgroundTransfer.reclaimAllToForeground()
                await coreServices.downloadQueue.reclaimFromBackground(taskIDs: reclaimedIDs)
                _ = try? await coreServices.backgroundTransfer.reconcilePendingChunks()
                if shouldResumePan {
                    try? await pan.resumeAll()
                }
            }.value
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

    func handleNetworkStateChange(_ state: NetworkPathState) async {
        let policy = await core.netGuard.policy
        switch state {
        case .cellular, .constrained:
            guard policy != .allow else { return }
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
            if activePanCount > 0 {
                try? await panEngine.pauseAll()
                pausedPanForMeteredNetwork = true
            }

            let totalAffected = max(activeVideoCount, heldVideoCount) + activePanCount
            if policy == .ask && totalAffected > 0 {
                await presentMeteredPrompt(pausedCount: totalAffected, force: false)
            }
            if activeVideoCount > 0 || activePanCount > 0 {
                refreshSidebarMetadata()
            }

        case .wifi:
            isMeteredPromptPresented = false
            meteredPausedCount = 0
            meteredRemainingBytes = 0
            let videoTasks = await core.downloadQueue.tasks()
            let hasHeldVideo = videoTasks.contains(where: \.heldByNetwork)
            if hasHeldVideo {
                await core.downloadQueue.resumeHeldByNetwork()
            }
            if pausedPanForMeteredNetwork {
                pausedPanForMeteredNetwork = false
                try? await panEngine.resumeAll()
            }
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
        if !force {
            let policy = await core.netGuard.policy
            guard policy == .ask else { return }
        }
        let videoTasks = await core.downloadQueue.tasks()
        let panTasks = (try? await panEngine.listTasks()) ?? []
        let heldVideoCount = videoTasks.filter(\.heldByNetwork).count
        let pausedPanCount = pausedPanForMeteredNetwork ? panTasks.filter { $0.status == .paused }.count : 0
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
                .filter { $0.status == .paused }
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
        await core.netGuard.setPolicy(.allow)
        await core.downloadQueue.resumeHeldByNetwork()
        let videoTasks = await core.downloadQueue.tasks()
        for task in videoTasks where task.status == .paused {
            await core.downloadQueue.resume(taskID: task.id, bypassMeteredGuard: true)
        }
        try? await panEngine.resumeAll()
        pausedPanForMeteredNetwork = false
        isMeteredPromptPresented = false
        meteredPausedCount = 0
        meteredRemainingBytes = 0
        refreshSidebarMetadata()
    }

    func waitForWiFi() async {
        isMeteredPromptPresented = false
        let videoTasks = await core.downloadQueue.tasks()
        if videoTasks.contains(where: {
            $0.status == .queued || $0.status == .running || $0.status == .backgroundDownloading
        }) {
            await core.downloadQueue.pauseAll(reason: .meteredNetwork)
        }
        let panTasks = (try? await panEngine.listTasks()) ?? []
        if panTasks.contains(where: \.isActive) {
            try? await panEngine.pauseAll()
            pausedPanForMeteredNetwork = true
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
            panEventsTask = PanEngineSeam.startEventRelay(
                panEngine: panEngine,
                progressStore: core.progressStore,
                onTasksChanged: { [weak self] tasks in
                    let includesCompletion = tasks.contains { $0.status == .done }
                    Task { @MainActor [weak self] in
                        self?.scheduleSidebarMetadataRefresh(includeLibrary: includesCompletion)
                    }
                },
                onCaptchaAsked: { [weak self] in
                    Task { @MainActor [weak self] in
                        await self?.checkPendingCaptchas()
                    }
                }
            )
        }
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
