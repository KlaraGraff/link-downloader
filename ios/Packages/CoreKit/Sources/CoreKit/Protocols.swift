import Foundation

/// Embedded CPython runtime bridge (PLAN.md §4 / §5.1 / §6).
public protocol PythonRuntime: Sendable {
    func start() async throws
    func preload() async throws -> RuntimeDiagnostics
    func call(function: String, argsJSON: String) async throws -> String
    func diagnostics() async -> RuntimeDiagnostics
}

/// URL extraction & metadata parser (PLAN.md §4 / §7).
public protocol ParseService: Sendable {
    func extractURLs(from text: String) async -> [String]
    func parse(url: String) async throws -> ParsedMedia
    func cancel(cardID: String) async
}

/// Persistent download queue state machine (PLAN.md §4 / §7).
public protocol DownloadQueue: Sendable {
    func tasks() async -> [DownloadTaskRecord]
    func enqueue(media: ParsedMedia, optionIndex: Int, flags: DownloadFlags) async throws -> DownloadTaskRecord
    func pause(taskID: String) async
    func resume(taskID: String) async
    func cancel(taskID: String) async
    func retry(taskID: String) async
}

/// Lock-protected, throttled progress store (PLAN.md §6: UI reads snapshots at <= 4 Hz).
public protocol ProgressStore: Sendable {
    func update(_ progress: TaskProgress) async
    func snapshot() async -> [String: TaskProgress]
    func remove(taskID: String) async
}

/// Three-tier background download handoff manager (PLAN.md §4 / §8).
public protocol BackgroundTransfer: Sendable {
    func prepareHandoff(taskID: String) async throws -> [BackgroundChunkRange]
    func reconcilePendingChunks() async throws -> Int
}

/// Cellular / constrained network guard (PLAN.md §4 / §8).
public protocol NetGuard: Sendable {
    var policy: MeteredNetworkPolicy { get async }
    func currentState() async -> NetworkPathState
    func setPolicy(_ policy: MeteredNetworkPolicy) async
}

/// Download history, sections, and media library storage (PLAN.md §4 / §7 / §9).
public protocol Library: Sendable {
    func recentDownloads(limit: Int) async -> [HistoryItem]
    func searchHistory(query: String, sectionID: Int64?) async -> [HistoryItem]
    func sections() async -> [LibrarySection]
}

/// Swift host callbacks exposed to embedded Python (PLAN.md §4 / §5.1 / §5.3).
public protocol HostServices: Sendable {
    func evaluateJavaScript(_ script: String) async throws -> String
    func encrypt(_ data: Data) async throws -> Data
    func decrypt(_ data: Data) async throws -> Data
}

/// Aggregates all CoreKit service protocols for dependency injection into SwiftUI.
public struct CoreServices: Sendable {
    public let pythonRuntime: any PythonRuntime
    public let parseService: any ParseService
    public let downloadQueue: any DownloadQueue
    public let progressStore: any ProgressStore
    public let backgroundTransfer: any BackgroundTransfer
    public let netGuard: any NetGuard
    public let library: any Library
    public let hostServices: any HostServices

    public init(
        pythonRuntime: any PythonRuntime,
        parseService: any ParseService,
        downloadQueue: any DownloadQueue,
        progressStore: any ProgressStore,
        backgroundTransfer: any BackgroundTransfer,
        netGuard: any NetGuard,
        library: any Library,
        hostServices: any HostServices
    ) {
        self.pythonRuntime = pythonRuntime
        self.parseService = parseService
        self.downloadQueue = downloadQueue
        self.progressStore = progressStore
        self.backgroundTransfer = backgroundTransfer
        self.netGuard = netGuard
        self.library = library
        self.hostServices = hostServices
    }
}
