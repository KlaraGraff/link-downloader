import Foundation

public actor FakePythonRuntime: PythonRuntime {
    private var started = false
    private var preloaded = false

    public init() {}

    public func start() async throws {
        started = true
    }

    public func preload() async throws -> RuntimeDiagnostics {
        started = true
        preloaded = true
        return await diagnostics()
    }

    public func call(function: String, argsJSON: String) async throws -> String {
        "{\"ok\":true,\"stub\":true,\"fn\":\"\(function)\"}"
    }

    public func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(
            pythonVersion: "3.13 (M0 Stub)",
            ytdlpVersion: "Pending M1",
            extractorCount: 0,
            preloadDurationMs: preloaded ? 1 : 0,
            isReady: started
        )
    }
}

public actor FakeParseService: ParseService {
    private var cancelledIDs: Set<String> = []

    public init() {}

    public func extractURLs(from text: String) async -> [String] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return detector.matches(in: text, options: [], range: range).compactMap { $0.url?.absoluteString }
    }

    public func parse(url: String) async throws -> ParsedMedia {
        ParsedMedia(
            id: UUID().uuidString,
            key: "preview-\(abs(url.hashValue))",
            title: "示例视频（预览数据）",
            platform: "B站",
            sourceURL: url,
            durationSeconds: 185,
            options: [
                MediaOption(id: 0, label: "1080P 高清", container: "mp4", sizeBytes: 42_500_000),
                MediaOption(id: 1, label: "720P 标清", container: "mp4", sizeBytes: 21_000_000)
            ]
        )
    }

    public func cancel(cardID: String) async {
        cancelledIDs.insert(cardID)
    }
}

public actor FakeDownloadQueue: DownloadQueue {
    private var items: [DownloadTaskRecord]

    public init(initialTasks: [DownloadTaskRecord] = []) {
        self.items = initialTasks
    }

    public func tasks() async -> [DownloadTaskRecord] {
        items
    }

    public func enqueue(media: ParsedMedia, optionIndex: Int, flags: DownloadFlags) async throws -> DownloadTaskRecord {
        let label = media.options.indices.contains(optionIndex) ? media.options[optionIndex].label : "默认清晰度"
        let record = DownloadTaskRecord(
            id: UUID().uuidString,
            title: media.title,
            platform: media.platform,
            optionLabel: label,
            status: .queued,
            flags: flags
        )
        items.insert(record, at: 0)
        return record
    }

    public func pause(taskID: String) async {
        updateStatus(taskID: taskID, to: .paused)
    }

    public func resume(taskID: String) async {
        updateStatus(taskID: taskID, to: .running)
    }

    public func cancel(taskID: String) async {
        updateStatus(taskID: taskID, to: .cancelled)
    }

    public func retry(taskID: String) async {
        updateStatus(taskID: taskID, to: .queued)
    }

    private func updateStatus(taskID: String, to status: DownloadStatus) {
        guard let idx = items.firstIndex(where: { $0.id == taskID }) else { return }
        let old = items[idx]
        items[idx] = DownloadTaskRecord(
            id: old.id,
            title: old.title,
            platform: old.platform,
            optionLabel: old.optionLabel,
            status: status,
            flags: old.flags,
            errorMessage: old.errorMessage,
            createdAt: old.createdAt
        )
    }
}

public actor FakeProgressStore: ProgressStore {
    private var latest: [String: TaskProgress] = [:]

    public init() {}

    public func update(_ progress: TaskProgress) async {
        latest[progress.taskID] = progress
    }

    public func snapshot() async -> [String: TaskProgress] {
        latest
    }

    public func remove(taskID: String) async {
        latest.removeValue(forKey: taskID)
    }
}

public actor FakeBackgroundTransfer: BackgroundTransfer {
    public init() {}

    public func prepareHandoff(taskID: String) async throws -> [BackgroundChunkRange] {
        []
    }

    public func reconcilePendingChunks() async throws -> Int {
        0
    }
}

public actor FakeNetGuard: NetGuard {
    public var policy: MeteredNetworkPolicy
    private var state: NetworkPathState

    public init(policy: MeteredNetworkPolicy = .ask, state: NetworkPathState = .wifi) {
        self.policy = policy
        self.state = state
    }

    public func currentState() async -> NetworkPathState {
        state
    }

    public func setPolicy(_ policy: MeteredNetworkPolicy) async {
        self.policy = policy
    }
}

public actor FakeLibrary: Library {
    private let history: [HistoryItem]
    private let sectionList: [LibrarySection]

    public init(history: [HistoryItem] = [], sections: [LibrarySection] = []) {
        self.history = history
        self.sectionList = sections
    }

    public func recentDownloads(limit: Int) async -> [HistoryItem] {
        Array(history.prefix(limit))
    }

    public func searchHistory(query: String, sectionID: Int64?) async -> [HistoryItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return history.filter { item in
            let matchesSection = sectionID == nil || item.sectionID == sectionID
            let matchesQuery = trimmed.isEmpty
                || item.title.localizedCaseInsensitiveContains(trimmed)
                || item.platform.localizedCaseInsensitiveContains(trimmed)
            return matchesSection && matchesQuery
        }
    }

    public func sections() async -> [LibrarySection] {
        sectionList
    }
}

public struct FakeHostServices: HostServices {
    public init() {}

    public func evaluateJavaScript(_ script: String) async throws -> String {
        ""
    }

    public func encrypt(_ data: Data) async throws -> Data {
        data
    }

    public func decrypt(_ data: Data) async throws -> Data {
        data
    }
}

public extension CoreServices {
    /// Empty-state services for M0 launch and SwiftUI Previews.
    static var emptyPreview: CoreServices {
        CoreServices(
            pythonRuntime: FakePythonRuntime(),
            parseService: FakeParseService(),
            downloadQueue: FakeDownloadQueue(),
            progressStore: FakeProgressStore(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: FakeNetGuard(),
            library: FakeLibrary(),
            hostServices: FakeHostServices()
        )
    }

    /// Populated services for SwiftUI Previews with sample data.
    static var populatedPreview: CoreServices {
        let sampleTask = DownloadTaskRecord(
            id: "preview-task-1",
            title: "示例 1080P 视频",
            platform: "B站",
            optionLabel: "1080P 高清",
            status: .running
        )
        let sampleHistory = [
            HistoryItem(
                id: 1,
                title: "演示视频 [1080P].mp4",
                platform: "B站",
                sourceURL: "https://www.bilibili.com/video/BV1GJ411x7h7",
                savedURI: "photos://preview-1",
                sizeBytes: 38_400_000,
                sectionID: 1
            )
        ]
        let sampleSections = [
            LibrarySection(id: 1, name: "收藏视频", iconName: "folder", kind: .video, itemCount: 1),
            LibrarySection(id: 2, name: "常用网盘", iconName: "externaldrive", kind: .pan, itemCount: 0)
        ]
        return CoreServices(
            pythonRuntime: FakePythonRuntime(),
            parseService: FakeParseService(),
            downloadQueue: FakeDownloadQueue(initialTasks: [sampleTask]),
            progressStore: FakeProgressStore(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: FakeNetGuard(),
            library: FakeLibrary(history: sampleHistory, sections: sampleSections),
            hostServices: FakeHostServices()
        )
    }
}
