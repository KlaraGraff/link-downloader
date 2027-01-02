import Foundation

// MARK: - Low-Level CPython Transport & Runtime (PLAN.md §5.1 / §6 / §15.1)

/// Low-level synchronous C-bridge seam (`PyHost.c` ↔ Swift) keeping `CoreKit` independent of `Python.xcframework`.
public protocol PyHostTransport: Sendable {
    func start(pythonHome: String, appSupport: String, caches: String) throws
    func call(function: String, argsJSON: String) throws -> String
    func setHostHandler(_ handler: @escaping @Sendable (_ kind: String, _ payloadJSON: String) -> String)
}

/// Embedded CPython runtime bridge (PLAN.md §4 / §5.1 / §6 / §15.1).
public protocol PythonRuntime: Sendable {
    func start() async throws
    func preload() async throws -> RuntimeDiagnostics
    func call(function: String, argsJSON: String) async throws -> String
    func cancelTask(taskID: String) async
    func cancelParse(cardID: String) async
    func applyPreferences(_ prefs: AppPreferences) async
    func setProxy(_ proxy: String) async
    func diagnostics() async -> RuntimeDiagnostics
}

public extension PythonRuntime {
    func cancelTask(taskID: String) async {}
    func cancelParse(cardID: String) async {}
    func applyPreferences(_ prefs: AppPreferences) async {}
    func setProxy(_ proxy: String) async {}
}

// MARK: - Swift Host Callbacks Exposed to Embedded Python (PLAN.md §5.1 / §5.3 / §15.1)

/// Reverse callbacks invoked by Python `_ldhost.call(kind, json)` with GIL released.
/// Implementations MUST NEVER synchronously re-enter `pyhost_call`.
public protocol HostServices: Sendable {
    func evaluateJavaScript(_ script: String) async throws -> String
    func isJavaScriptAvailable() async -> Bool
    func encrypt(_ data: Data) async throws -> Data
    func decrypt(_ data: Data) async throws -> Data
    func containerForCodec(codec: String, width: Int, height: Int, fps: Double, isHDR: Bool) async -> String
    func fetchPageHTML(url: String, marks: [String]) async throws -> String?
    func watchPageMedia(url: String, autoplayScript: String) async throws -> String
    func handleDownloadProgress(_ progress: TaskProgress) async
    func handleCoreUpdateProgress(_ fraction: Double) async
    func handleCommentProgress(jobID: String, progress: CommentProgress) async
    func handleParseNote(cardID: String, text: String) async -> Bool
    func handleClipRetry(taskID: String, text: String) async
}

public extension HostServices {
    func isJavaScriptAvailable() async -> Bool { true }
    func containerForCodec(codec: String, width: Int, height: Int, fps: Double, isHDR: Bool) async -> String { "" }
    func fetchPageHTML(url: String, marks: [String]) async throws -> String? { nil }
    func watchPageMedia(url: String, autoplayScript: String) async throws -> String { "{}" }
    func handleDownloadProgress(_ progress: TaskProgress) async {}
    func handleCoreUpdateProgress(_ fraction: Double) async {}
    func handleCommentProgress(jobID: String, progress: CommentProgress) async {}
    func handleParseNote(cardID: String, text: String) async -> Bool { true }
    func handleClipRetry(taskID: String, text: String) async {}
}

// MARK: - Link Intake & Parse Service (PLAN.md §4 / §7 / §15.1)

/// URL extraction, unwrapping, metadata parsing, collections, covers, and comments.
public protocol ParseService: Sendable {
    func unwrapLinks(in text: String) async -> String
    func extractURLs(from text: String) async -> [String]
    func noLinkReason(for text: String) async -> String?
    func needsQueue(url: String) async -> Bool
    func parse(url: String) async throws -> ParsedMedia
    func parseOutcome(
        url: String,
        probeCollection: Bool,
        cardID: String,
        onNote: @escaping @Sendable (String) -> Bool
    ) async throws -> ParseOutcome
    func cancel(cardID: String) async
    func collectionEntries(key: String) async throws -> PlaylistSheet
    func collectionSwitch(key: String, source: String) async throws -> [EpisodeEntry]
    func biliFavorites() async throws -> PlaylistSheet
    func downloadCover(mediaKey: String, outputDirectory: URL) async throws -> URL
    func fetchComments(
        url: String,
        options: CommentFetchOptions,
        outputRoot: URL,
        jobID: String,
        onProgress: @escaping @Sendable (CommentProgress) -> Void
    ) async throws -> CommentFetchResult
    func cancelComments(jobID: String) async
}

// MARK: - GRDB Storage Contract (PLAN.md §9 / §15.3)

/// Persistent store contract for `Application Support/ios.sqlite` (`downloads` & `bg_chunks`).
public protocol DownloadStore: Sendable {
    func fetchAllTasks() async throws -> [DownloadTaskRecord]
    func fetchTask(id: String) async throws -> DownloadTaskRecord?
    func upsertTask(_ record: DownloadTaskRecord) async throws
    func deleteTask(id: String) async throws
    /// Returns only the tasks changed by restart recovery.
    func resetInterruptedTasksToPaused() async throws -> [DownloadTaskRecord]

    /// Applies restart recovery and returns all tasks in fetchAllTasks order.
    func recoverTaskSnapshot() async throws -> [DownloadTaskRecord]

    func insertChunks(_ chunks: [BackgroundChunkRecord]) async throws
    func replaceChunks(taskID: String, with chunks: [BackgroundChunkRecord]) async throws -> [BackgroundChunkRecord]
    func markChunkDownloading(chunkID: Int64, sessionTaskIdentifier: Int) async throws
    func markChunksDownloading(_ updates: [(chunkID: Int64, sessionTaskIdentifier: Int)]) async throws
    func markChunkCompleted(chunkID: Int64, localFilePath: String) async throws
    func markChunkFlushedToPart(chunkID: Int64) async throws
    func markChunkFailed(chunkID: Int64) async throws
    func fetchChunks(taskID: String, states: Set<BackgroundChunkState>?) async throws -> [BackgroundChunkRecord]
    func fetchTaskIDsWithChunks(states: Set<BackgroundChunkState>) async throws -> [String]
    func markChunksReconciled(chunkIDs: [Int64]) async throws
    func deleteChunks(taskID: String) async throws
}

public extension DownloadStore {
    func recoverTaskSnapshot() async throws -> [DownloadTaskRecord] {
        _ = try await resetInterruptedTasksToPaused()
        return try await fetchAllTasks()
    }

    func replaceChunks(taskID: String, with chunks: [BackgroundChunkRecord]) async throws -> [BackgroundChunkRecord] {
        try await deleteChunks(taskID: taskID)
        try await insertChunks(chunks)
        return try await fetchChunks(taskID: taskID, states: nil)
    }

    func markChunksDownloading(_ updates: [(chunkID: Int64, sessionTaskIdentifier: Int)]) async throws {
        for update in updates {
            try await markChunkDownloading(
                chunkID: update.chunkID,
                sessionTaskIdentifier: update.sessionTaskIdentifier
            )
        }
    }

    func markChunkFlushedToPart(chunkID: Int64) async throws {}

    func fetchTaskIDsWithChunks(states: Set<BackgroundChunkState>) async throws -> [String] {
        []
    }
}

// MARK: - Download Queue & Throttled Progress (PLAN.md §6 / §7 / §15.2)

/// Persistent download queue state machine (PLAN.md §4 / §7 / §15.2).
public protocol DownloadQueue: Sendable {
    func tasks() async -> [DownloadTaskRecord]
    func enqueue(
        media: ParsedMedia,
        optionIndex: Int,
        flags: DownloadFlags,
        clipRange: TimeRangeSeconds?,
        pickedImageIndices: [Int]?
    ) async throws -> DownloadTaskRecord
    func pause(taskID: String, reason: PauseReason) async
    func resume(taskID: String, bypassMeteredGuard: Bool) async
    func cancel(taskID: String) async
    func retry(taskID: String) async
    func resolvePhotosSave(taskID: String, choice: PhotosSaveChoice) async
    func remove(taskID: String) async
    func clearFinished() async
    func recoverAfterLaunch() async
    func pauseAll(reason: PauseReason) async
    func resumeHeldByNetwork() async
    func reclaimFromBackground(taskIDs: [String]) async
    /// Waits until every pause and cancel in progress is recorded, or `isExpired` becomes true.
    func waitForStops(until isExpired: @escaping @Sendable () -> Bool) async
    func events() async -> AsyncStream<DownloadQueueEvent>
}

public enum PhotosSaveChoice: Sendable, Equatable { case alreadySaved, saveAgain }

public extension DownloadQueue {
    func resolvePhotosSave(taskID: String, choice: PhotosSaveChoice) async {}
    func enqueue(media: ParsedMedia, optionIndex: Int, flags: DownloadFlags) async throws -> DownloadTaskRecord {
        try await enqueue(media: media, optionIndex: optionIndex, flags: flags, clipRange: nil, pickedImageIndices: nil)
    }

    func pause(taskID: String) async {
        await pause(taskID: taskID, reason: .user)
    }

    func resume(taskID: String) async {
        await resume(taskID: taskID, bypassMeteredGuard: false)
    }

    func reclaimFromBackground(taskIDs: [String]) async {}
    func waitForStops(until isExpired: @escaping @Sendable () -> Bool) async {}

    /// Hands every running download over to the system.
    func handOver(to transfer: any BackgroundTransfer, isExpired: @escaping @Sendable () -> Bool) async {
        // Do not hand off post-processing/saving tasks (which would cancel them) or tasks
        // already transferring in background URLSession (`.backgroundDownloading`).
        let ids = await tasks().filter {
            $0.status.isActive && $0.status != .backgroundDownloading && !$0.status.isPostProcessing && $0.status != .finishing
        }.map(\.id)
        guard !isExpired() else { return }
        // Also with no candidates: a handoff from the last trip may be giving its task back right now.
        await transfer.handleAppDidEnterBackground(activeTaskIDs: ids, isExpired: isExpired) {
            await pause(taskID: $0, reason: .backgroundSuspended)
        }
    }
}

/// Lock-protected, throttled progress store (PLAN.md §6: UI reads dirty snapshots at <= 4 Hz).
public protocol ProgressStore: Sendable {
    func update(_ progress: TaskProgress) async
    func updateBatch(_ items: [TaskProgress]) async
    func snapshot() async -> [String: TaskProgress]
    func consumeDirtySnapshot() async -> [String: TaskProgress]
    func remove(taskID: String) async
}

// MARK: - Three-Tier Background Transfer & Network Guard (PLAN.md §8 / §15.2)

/// Three-tier background download handoff manager:
/// Tier 1 (iOS 26+ `BGContinuedProcessingTask`), Tier 2 (`URLSession` background chunks + `.vdstate`), Tier 3 (`beginBackgroundTask` pause + notification).
public protocol BackgroundTransfer: Sendable {
    func beginContinuedProcessing(taskID: String, title: String) async
    func updateContinuedProgress(taskID: String, completedBytes: Int64, totalBytes: Int64) async
    func endContinuedProcessing(taskID: String, success: Bool) async
    func prepareHandoff(taskID: String) async throws -> [BackgroundChunkRange]
    func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) async
    func reconcilePendingChunks() async throws -> Int
    func reconcilePendingChunks(forTaskID taskID: String) async throws -> Int
    /// Whether the system still downloads the rest of this task. Starts parts that were waiting for a free slot.
    func continueSystemDownload(taskID: String) async -> Bool
    /// Pauses a system download that only the system can go on with. `continueSystemDownload` lets it go on.
    func holdSystemDownload(taskID: String) async
    /// Has the queue finish a download that `continueSystemDownload` left to the system, if it is over by now.
    func finishSystemDownloadIfOver(taskID: String) async
    func handleAppDidEnterBackground(
        activeTaskIDs: [String],
        isExpired: (@Sendable () -> Bool)?,
        onPauseTask: @escaping @Sendable (String) async -> Void
    ) async
    func cancelAndReclaim(taskID: String, flushCompleted: Bool) async -> Bool
    func reclaimAllToForeground() async -> [String]
    func isContinuedProcessingActive(for taskID: String) async -> Bool
}

public extension BackgroundTransfer {
    func handleAppDidEnterBackground(
        activeTaskIDs: [String],
        isExpired: (@Sendable () -> Bool)?,
        onPauseTask: @escaping @Sendable (String) async -> Void
    ) async {}

    func cancelAndReclaim(taskID: String, flushCompleted: Bool) async -> Bool {
        false
    }

    func continueSystemDownload(taskID: String) async -> Bool {
        false
    }

    func holdSystemDownload(taskID: String) async {
        _ = await cancelAndReclaim(taskID: taskID, flushCompleted: true)
    }

    func finishSystemDownloadIfOver(taskID: String) async {}

    func reclaimAllToForeground() async -> [String] {
        []
    }

    func isContinuedProcessingActive(for taskID: String) async -> Bool {
        false
    }
}

/// Cellular / constrained network guard (PLAN.md §4 / §8 / §15.2).
public protocol NetGuard: Sendable {
    /// True only when a known path and the current policy permit unattended recovery.
    var canAutoResumeDownloads: Bool { get async }
    var policy: MeteredNetworkPolicy { get async }
    var isBlocked: Bool { get async }
    var allowsCellularAccess: Bool { get async }
    var hasDeclinedCellularPrompt: Bool { get async }
    func currentState() async -> NetworkPathState
    func setPolicy(_ policy: MeteredNetworkPolicy) async
    func recordCellularDeclined() async
    func clearCellularDeclined() async
    func stateStream() async -> AsyncStream<NetworkPathState>
}

public extension NetGuard {
    var canAutoResumeDownloads: Bool {
        get async {
            let state = await currentState()
            let currentPolicy = await policy
            return state == .wifi || (state != .offline && currentPolicy == .allow)
        }
    }

    var allowsCellularAccess: Bool {
        get async {
            await policy == .allow
        }
    }

    var hasDeclinedCellularPrompt: Bool {
        get async { false }
    }

    func recordCellularDeclined() async {}

    func clearCellularDeclined() async {}
}

// MARK: - Media Saving & Library (PLAN.md §7 / §9 / §15.4)

/// Native iOS persistence into Photos (`PHPhotoLibrary` `.addOnly`) and Files (`Documents/链接解析下载器/`).
public protocol MediaSaver: Sendable {
    func safeFilename(_ rawTitle: String, maxLength: Int) -> String
    func saveVideo(fileURL: URL, suggestedFilename: String, destination: SaveDestination) async throws -> SavedMediaResult
    func saveGallery(
        files: [URL],
        livePhotoPairs: [LivePhotoPairPath],
        albumTitle: String?
    ) async throws -> SavedMediaResult
    func saveExtra(fileURL: URL, category: ExtraFileCategory, filename: String) async throws -> URL
    func resolveAsset(savedURI: String) async -> ResolvedMediaAsset
}

/// Download history, parse records, sections, and media library storage (PLAN.md §4 / §7 / §9 / §15.4).
/// Reads throw when the history can't be read, so a failure is never taken for an empty history.
public protocol Library: Sendable {
    func recentDownloads(limit: Int) async throws -> [HistoryItem]
    func searchHistory(query: String, sectionID: Int64?) async throws -> [HistoryItem]
    func recordDownload(mediaKey: String, optionIndex: Int, savedURI: String, sizeBytes: Int64, qualitySuffix: String, outputs: [SavedOutput]?) async throws
    func historyDetails(id: Int64, mediaInfoJSON: String, locationLabel: String) async throws -> [HistoryDetailRow]
    /// Everything each download saved. Records from older versions are left out.
    func historyOutputs(ids: [Int64]) async throws -> [Int64: [SavedOutput]]
    func renameHistory(id: Int64, title: String) async throws
    func moveHistory(id: Int64, sectionID: Int64?) async throws
    func deleteHistory(id: Int64) async throws
    func clearHistory() async throws

    func addParseRecord(
        kind: SectionKind,
        parseKey: String,
        title: String,
        platform: String,
        uploader: String,
        sourceURL: String,
        summaryInfo: String,
        count: Int,
        sizeBytes: Int64
    ) async throws -> Int64
    func listParseRecords(query: String, kind: SectionKind?, sectionID: Int64?, limit: Int) async throws -> [ParseRecord]
    func parseCounts() async throws -> ParseRecordCounts
    func renameParseRecord(id: Int64, title: String) async throws
    func moveParseRecord(id: Int64, sectionID: Int64?) async throws
    func deleteParseRecord(id: Int64) async throws
    func clearParseRecords(kind: SectionKind?) async throws

    func sections() async throws -> [LibrarySection]
    func createSection(name: String, iconName: String, kind: SectionKind) async throws -> Int64
    func updateSection(id: Int64, name: String, iconName: String) async throws
    func setSectionHidden(id: Int64, hidden: Bool) async throws
    func deleteSection(id: Int64) async throws -> Bool
}

// MARK: - Auth, Core Update, Help & Preferences (PLAN.md §10 / M8 / M11)

public protocol AuthService: Sendable {
    func biliStatus() async -> BiliAccountStatus
    func startBiliQR(outputPNGURL: URL) async throws -> URL
    func pollBiliQR() async -> QRLoginPollStatus
    func saveBiliCookies(cookieHeader: String) async throws -> BiliAccountStatus
    func logoutBili() async -> BiliAccountStatus

    func cookieSites() async -> [CookieSiteStatus]
    func importCookiesFile(at fileURL: URL) async throws -> [String]
    func saveSiteCookies(site: String, cookiesByDomain: [String: [String: String]]) async throws -> [CookieSiteStatus]
    func clearCookies(site: String?) async throws -> [CookieSiteStatus]
    func checkAllLogins(force: Bool) async -> [String: LoginCheckResult]
    func testLogin(site: String) async -> LoginCheckResult
}

public protocol CoreUpdateService: Sendable {
    func info() async -> CoreUpdateInfo
    func checkLatest(channel: CoreUpdateChannel) async throws -> CoreLatestCheck
    func installUpdate(
        channel: CoreUpdateChannel,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> CoreUpdateResult
    func resetOverride() async throws
    func checkAppUpdate(currentVersion: String, buildVersion: String?) async throws -> AppReleaseInfo
}

public extension CoreUpdateService {
    func checkAppUpdate(currentVersion: String) async throws -> AppReleaseInfo {
        try await checkAppUpdate(currentVersion: currentVersion, buildVersion: nil)
    }
}

public protocol HelpService: Sendable {
    func loadHelpGuide() async throws -> HelpGuideContent
}

public protocol PreferencesStore: Sendable {
    func load() async -> AppPreferences
    func save(_ preferences: AppPreferences) async
}

// MARK: - Aggregated DI Container

/// Aggregates all CoreKit service protocols for dependency injection into SwiftUI & ViewModels.
public struct CoreServices: Sendable {
    public let paths: StoragePaths
    public let pythonRuntime: any PythonRuntime
    public let parseService: any ParseService
    public let downloadStore: any DownloadStore
    public let downloadQueue: any DownloadQueue
    public let progressStore: any ProgressStore
    public let backgroundTransfer: any BackgroundTransfer
    public let netGuard: any NetGuard
    public let mediaSaver: any MediaSaver
    public let library: any Library
    public let hostServices: any HostServices
    public let authService: any AuthService
    public let coreUpdateService: any CoreUpdateService
    public let helpService: any HelpService
    public let preferencesStore: any PreferencesStore

    public init(
        paths: StoragePaths = .live(),
        pythonRuntime: any PythonRuntime,
        parseService: any ParseService,
        downloadStore: any DownloadStore = FakeDownloadStore(),
        downloadQueue: any DownloadQueue,
        progressStore: any ProgressStore,
        backgroundTransfer: any BackgroundTransfer,
        netGuard: any NetGuard,
        mediaSaver: any MediaSaver = FakeMediaSaver(),
        library: any Library,
        hostServices: any HostServices,
        authService: any AuthService = FakeAuthService(),
        coreUpdateService: any CoreUpdateService = FakeCoreUpdateService(),
        helpService: any HelpService = FakeHelpService(),
        preferencesStore: any PreferencesStore = FakePreferencesStore()
    ) {
        self.paths = paths
        self.pythonRuntime = pythonRuntime
        self.parseService = parseService
        self.downloadStore = downloadStore
        self.downloadQueue = downloadQueue
        self.progressStore = progressStore
        self.backgroundTransfer = backgroundTransfer
        self.netGuard = netGuard
        self.mediaSaver = mediaSaver
        self.library = library
        self.hostServices = hostServices
        self.authService = authService
        self.coreUpdateService = coreUpdateService
        self.helpService = helpService
        self.preferencesStore = preferencesStore
    }
}
