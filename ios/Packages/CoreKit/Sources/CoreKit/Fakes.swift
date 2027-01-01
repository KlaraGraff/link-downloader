import Foundation

// MARK: - FakePyHostTransport & FakePythonRuntime

public final class FakePyHostTransport: PyHostTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var hostHandler: (@Sendable (String, String) -> String)?
    private var customResponses: [String: String]

    public init(customResponses: [String: String] = [:]) {
        self.customResponses = customResponses
    }

    public func start(pythonHome: String, appSupport: String, caches: String) throws {
        lock.lock()
        started = true
        lock.unlock()
    }

    public func call(function: String, argsJSON: String) throws -> String {
        lock.lock()
        let isStarted = started
        let response = customResponses[function]
        lock.unlock()
        guard isStarted else { throw PythonBridgeError.notStarted }
        return response ?? "{\"ok\":true,\"data\":{\"stub\":true,\"fn\":\"\(function)\"}}"
    }

    public func setHostHandler(_ handler: @escaping @Sendable (String, String) -> String) {
        lock.lock()
        hostHandler = handler
        lock.unlock()
    }

    public func simulateHostCallback(kind: String, payloadJSON: String) -> String {
        lock.lock()
        let handler = hostHandler
        lock.unlock()
        return handler?(kind, payloadJSON) ?? "{\"ok\":true}"
    }
}

public actor FakePythonRuntime: PythonRuntime {
    private var started = false
    private var preloaded = false
    private var cancelledTasks: Set<String> = []
    private var cancelledParses: Set<String> = []
    public private(set) var appliedProxies: [String] = []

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

    public func cancelTask(taskID: String) async {
        cancelledTasks.insert(taskID)
    }

    public func cancelParse(cardID: String) async {
        cancelledParses.insert(cardID)
    }

    public func applyPreferences(_ prefs: AppPreferences) async {}

    public func setProxy(_ proxy: String) async {
        appliedProxies.append(proxy)
    }

    public func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(
            pythonVersion: "3.13 (Stub)",
            ytdlpVersion: "Pending M1",
            extractorCount: 0,
            preloadDurationMs: preloaded ? 1 : 0,
            isReady: started
        )
    }
}

// MARK: - FakeParseService

public actor FakeParseService: ParseService {
    private var cancelledIDs: Set<String> = []
    private var cancelledCommentJobs: Set<String> = []
    private let historyHits: [HistoryHit]

    /// `historyHits` makes every parsed video look downloaded before.
    public init(historyHits: [HistoryHit] = []) {
        self.historyHits = historyHits
    }

    public func unwrapLinks(in text: String) async -> String {
        text
    }

    public func extractURLs(from text: String) async -> [String] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return detector.matches(in: text, options: [], range: range).compactMap { $0.url?.absoluteString }
    }

    public func noLinkReason(for text: String) async -> String? {
        nil
    }

    public func needsQueue(url: String) async -> Bool {
        url.lowercased().contains("douyin.com")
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
                MediaOption(id: 0, label: "1080P 高清", container: "mp4", sizeBytes: 42_500_000, tag: "1080P", resolution: 1080, streamCount: 2),
                MediaOption(id: 1, label: "720P 标清", container: "mp4", sizeBytes: 21_000_000, tag: "720P", resolution: 720, streamCount: 2)
            ],
            uploader: "示例 UP 主",
            hasDanmaku: true,
            commentCount: 128,
            historyHits: historyHits
        )
    }

    public func parseOutcome(
        url: String,
        probeCollection: Bool,
        cardID: String,
        onNote: @escaping @Sendable (String) -> Bool
    ) async throws -> ParseOutcome {
        if cancelledIDs.contains(cardID) {
            throw PythonBridgeError.cancelled
        }
        let media = try await parse(url: url)
        return .video(media)
    }

    public func cancel(cardID: String) async {
        cancelledIDs.insert(cardID)
    }

    public func collectionEntries(key: String) async throws -> PlaylistSheet {
        PlaylistSheet(
            key: key,
            kind: "playlist",
            title: "示例合集",
            platform: "B站",
            entries: [
                EpisodeEntry(index: 0, url: "https://www.bilibili.com/video/BV1GJ411x7h7", title: "第 1 集 示例", durationSeconds: 185)
            ],
            episodeCount: 1
        )
    }

    public func collectionSwitch(key: String, source: String) async throws -> [EpisodeEntry] {
        [
            EpisodeEntry(index: 0, url: "https://www.bilibili.com/video/BV1GJ411x7h7", title: "切换来源后的第 1 集", durationSeconds: 185)
        ]
    }

    public func biliFavorites() async throws -> PlaylistSheet {
        PlaylistSheet(key: "bililist:preview", kind: "favorites", title: "我的 B站 收藏夹", platform: "B站")
    }

    public func downloadCover(mediaKey: String, outputDirectory: URL) async throws -> URL {
        outputDirectory.appendingPathComponent("cover.jpg")
    }

    public func fetchComments(
        url: String,
        options: CommentFetchOptions,
        outputRoot: URL,
        jobID: String,
        onProgress: @escaping @Sendable (CommentProgress) -> Void
    ) async throws -> CommentFetchResult {
        onProgress(CommentProgress(stage: "完成", fetchedMain: 0, fetchedSub: 0, fetchedPictures: 0))
        return CommentFetchResult(
            key: "preview-comments",
            title: "示例评论导出",
            outputDirectory: outputRoot.path,
            folderName: "preview-comments",
            files: ["html": "comments.html"]
        )
    }

    public func cancelComments(jobID: String) async {
        cancelledCommentJobs.insert(jobID)
    }
}

// MARK: - FakeDownloadStore

public actor FakeDownloadStore: DownloadStore {
    private var tasksByID: [String: DownloadTaskRecord] = [:]
    private var chunksByID: [Int64: BackgroundChunkRecord] = [:]
    private var nextChunkID: Int64 = 1

    public init(initialTasks: [DownloadTaskRecord] = []) {
        for task in initialTasks {
            tasksByID[task.id] = task
        }
    }

    public func fetchAllTasks() async throws -> [DownloadTaskRecord] {
        tasksByID.values.sorted { $0.createdAt > $1.createdAt }
    }

    public func fetchTask(id: String) async throws -> DownloadTaskRecord? {
        tasksByID[id]
    }

    public func upsertTask(_ record: DownloadTaskRecord) async throws {
        tasksByID[record.id] = record
    }

    public func deleteTask(id: String) async throws {
        tasksByID.removeValue(forKey: id)
        chunksByID = chunksByID.filter { $0.value.taskID != id }
    }

    public func resetInterruptedTasksToPaused() async throws -> [DownloadTaskRecord] {
        var changed: [DownloadTaskRecord] = []
        for (id, record) in tasksByID {
            let nextStatus = DownloadStateMachine.statusAfterAppRestart(
                from: record.status,
                hasSavedURI: record.savedURI != nil
            )
            if nextStatus != record.status {
                let updated = record.updating(status: nextStatus)
                tasksByID[id] = updated
                changed.append(updated)
            }
        }
        return changed
    }

    public func insertChunks(_ chunks: [BackgroundChunkRecord]) async throws {
        for chunk in chunks {
            let id = chunk.id > 0 ? chunk.id : nextChunkID
            nextChunkID = max(nextChunkID, id + 1)
            chunksByID[id] = BackgroundChunkRecord(
                id: id,
                taskID: chunk.taskID,
                streamIndex: chunk.streamIndex,
                partFilePath: chunk.partFilePath,
                startOffset: chunk.startOffset,
                endOffset: chunk.endOffset,
                state: chunk.state,
                localFilePath: chunk.localFilePath,
                sessionTaskIdentifier: chunk.sessionTaskIdentifier,
                retryCount: chunk.retryCount,
                updatedAt: chunk.updatedAt
            )
        }
    }

    public func replaceChunks(
        taskID: String,
        with chunks: [BackgroundChunkRecord]
    ) async throws -> [BackgroundChunkRecord] {
        chunksByID = chunksByID.filter { $0.value.taskID != taskID }
        var inserted: [BackgroundChunkRecord] = []
        inserted.reserveCapacity(chunks.count)
        for chunk in chunks {
            let id = nextChunkID
            nextChunkID += 1
            let stored = BackgroundChunkRecord(
                id: id,
                taskID: taskID,
                streamIndex: chunk.streamIndex,
                partFilePath: chunk.partFilePath,
                startOffset: chunk.startOffset,
                endOffset: chunk.endOffset,
                state: chunk.state,
                localFilePath: chunk.localFilePath,
                sessionTaskIdentifier: chunk.sessionTaskIdentifier,
                retryCount: chunk.retryCount,
                updatedAt: chunk.updatedAt
            )
            chunksByID[id] = stored
            inserted.append(stored)
        }
        return inserted
    }

    public func markChunkDownloading(chunkID: Int64, sessionTaskIdentifier: Int) async throws {
        guard let old = chunksByID[chunkID] else { return }
        chunksByID[chunkID] = BackgroundChunkRecord(
            id: old.id,
            taskID: old.taskID,
            streamIndex: old.streamIndex,
            partFilePath: old.partFilePath,
            startOffset: old.startOffset,
            endOffset: old.endOffset,
            state: .downloading,
            localFilePath: old.localFilePath,
            sessionTaskIdentifier: sessionTaskIdentifier,
            retryCount: old.retryCount,
            updatedAt: Date()
        )
    }

    public func markChunksDownloading(
        _ updates: [(chunkID: Int64, sessionTaskIdentifier: Int)]
    ) async throws {
        for update in updates {
            try await markChunkDownloading(
                chunkID: update.chunkID,
                sessionTaskIdentifier: update.sessionTaskIdentifier
            )
        }
    }

    public func markChunkCompleted(chunkID: Int64, localFilePath: String) async throws {
        guard let old = chunksByID[chunkID] else { return }
        chunksByID[chunkID] = BackgroundChunkRecord(
            id: old.id,
            taskID: old.taskID,
            streamIndex: old.streamIndex,
            partFilePath: old.partFilePath,
            startOffset: old.startOffset,
            endOffset: old.endOffset,
            state: .completed,
            localFilePath: localFilePath,
            sessionTaskIdentifier: old.sessionTaskIdentifier,
            retryCount: old.retryCount,
            updatedAt: Date()
        )
    }

    public func markChunkFlushedToPart(chunkID: Int64) async throws {
        guard let old = chunksByID[chunkID] else { return }
        chunksByID[chunkID] = BackgroundChunkRecord(
            id: old.id,
            taskID: old.taskID,
            streamIndex: old.streamIndex,
            partFilePath: old.partFilePath,
            startOffset: old.startOffset,
            endOffset: old.endOffset,
            state: .completed,
            localFilePath: nil,
            sessionTaskIdentifier: old.sessionTaskIdentifier,
            retryCount: old.retryCount,
            updatedAt: Date()
        )
    }

    public func markChunkFailed(chunkID: Int64) async throws {
        guard let old = chunksByID[chunkID] else { return }
        chunksByID[chunkID] = BackgroundChunkRecord(
            id: old.id,
            taskID: old.taskID,
            streamIndex: old.streamIndex,
            partFilePath: old.partFilePath,
            startOffset: old.startOffset,
            endOffset: old.endOffset,
            state: .failed,
            localFilePath: old.localFilePath,
            sessionTaskIdentifier: old.sessionTaskIdentifier,
            retryCount: old.retryCount + 1,
            updatedAt: Date()
        )
    }

    public func fetchChunks(taskID: String, states: Set<BackgroundChunkState>?) async throws -> [BackgroundChunkRecord] {
        chunksByID.values
            .filter { $0.taskID == taskID && (states == nil || states!.contains($0.state)) }
            .sorted { $0.startOffset < $1.startOffset }
    }

    public func fetchTaskIDsWithChunks(states: Set<BackgroundChunkState>) async throws -> [String] {
        guard !states.isEmpty else { return [] }
        return Set(chunksByID.values.filter { states.contains($0.state) }.map(\.taskID)).sorted()
    }

    public func markChunksReconciled(chunkIDs: [Int64]) async throws {
        for id in chunkIDs {
            guard let old = chunksByID[id] else { continue }
            chunksByID[id] = BackgroundChunkRecord(
                id: old.id,
                taskID: old.taskID,
                streamIndex: old.streamIndex,
                partFilePath: old.partFilePath,
                startOffset: old.startOffset,
                endOffset: old.endOffset,
                state: .reconciled,
                localFilePath: old.localFilePath,
                sessionTaskIdentifier: old.sessionTaskIdentifier,
                retryCount: old.retryCount,
                updatedAt: Date()
            )
        }
    }

    public func deleteChunks(taskID: String) async throws {
        chunksByID = chunksByID.filter { $0.value.taskID != taskID }
    }
}

// MARK: - FakeDownloadQueue

public actor FakeDownloadQueue: DownloadQueue {
    private var items: [DownloadTaskRecord]
    private var continuations: [UUID: AsyncStream<DownloadQueueEvent>.Continuation] = [:]

    public init(initialTasks: [DownloadTaskRecord] = []) {
        self.items = initialTasks
    }

    public func tasks() async -> [DownloadTaskRecord] {
        items
    }

    public func enqueue(
        media: ParsedMedia,
        optionIndex: Int,
        flags: DownloadFlags,
        clipRange: TimeRangeSeconds?,
        pickedImageIndices: [Int]?
    ) async throws -> DownloadTaskRecord {
        let opt = media.options.indices.contains(optionIndex) ? media.options[optionIndex] : nil
        let label = opt?.label ?? "默认清晰度"
        let record = DownloadTaskRecord(
            id: UUID().uuidString,
            title: media.title,
            platform: media.platform,
            optionLabel: label,
            status: .queued,
            flags: flags,
            mediaKey: media.key,
            sourceURL: media.sourceURL,
            optionIndex: optionIndex,
            clipRange: clipRange,
            pickedImageIndices: pickedImageIndices,
            totalBytes: opt?.sizeBytes
        )
        items.insert(record, at: 0)
        broadcast(.taskUpdated(record))
        return record
    }

    public func pause(taskID: String, reason: PauseReason) async {
        updateStatus(taskID: taskID, to: .paused, heldByNet: reason == .meteredNetwork)
    }

    public func resume(taskID: String, bypassMeteredGuard: Bool) async {
        guard let idx = items.firstIndex(where: { $0.id == taskID }) else { return }
        let old = items[idx]
        guard DownloadStateMachine.canTransition(from: old.status, to: .queued) || old.status == .paused else { return }
        let updated = old.updating(
            status: .running,
            heldByNetwork: false,
            exemptFromNetworkGuard: bypassMeteredGuard ? true : old.exemptFromNetworkGuard
        )
        items[idx] = updated
        broadcast(.taskUpdated(updated))
    }

    public func cancel(taskID: String) async {
        guard let idx = items.firstIndex(where: { $0.id == taskID }) else { return }
        guard items[idx].status.isCancellable || items[idx].status == .paused || items[idx].status == .failed else { return }
        updateStatus(taskID: taskID, to: .cancelled)
    }

    public func retry(taskID: String) async {
        updateStatus(taskID: taskID, to: .queued)
    }

    public func resolvePhotosSave(taskID: String, choice: PhotosSaveChoice) async {
        guard let index = items.firstIndex(where: { $0.id == taskID }), items[index].needsPhotoConfirmation else { return }
        let updated = items[index].updating(status: choice == .alreadySaved ? .done : .queued,
                                            clearError: true, savedWhere: choice == .alreadySaved ? "系统相册" : nil)
        items[index] = updated
        broadcast(.taskUpdated(updated))
    }

    public func remove(taskID: String) async {
        guard let idx = items.firstIndex(where: { $0.id == taskID }), !items[idx].status.isActive else { return }
        items.remove(at: idx)
        broadcast(.taskRemoved(taskID))
    }

    public func clearFinished() async {
        let removedIDs = items.filter { $0.status == .done || $0.status == .cancelled }.map(\.id)
        items.removeAll { $0.status == .done || $0.status == .cancelled }
        for id in removedIDs {
            broadcast(.taskRemoved(id))
        }
    }

    public func recoverAfterLaunch() async {
        items = items.map { record in
            let next = DownloadStateMachine.statusAfterAppRestart(from: record.status, hasSavedURI: record.savedURI != nil)
            return next == record.status ? record : record.updating(status: next)
        }
        broadcast(.snapshot(items))
    }

    public func pauseAll(reason: PauseReason) async {
        for task in items where task.status == .queued || task.status == .running {
            await pause(taskID: task.id, reason: reason)
        }
    }

    public func resumeHeldByNetwork() async {
        for task in items where task.status == .paused && task.heldByNetwork {
            await resume(taskID: task.id, bypassMeteredGuard: false)
        }
    }

    public func reclaimFromBackground(taskIDs: [String]) async {}

    public func events() async -> AsyncStream<DownloadQueueEvent> {
        let id = UUID()
        let currentItems = items
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.yield(.snapshot(currentItems))
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func broadcast(_ event: DownloadQueueEvent) {
        for cont in continuations.values {
            cont.yield(event)
        }
    }

    private func updateStatus(taskID: String, to status: DownloadStatus, heldByNet: Bool? = nil) {
        guard let idx = items.firstIndex(where: { $0.id == taskID }) else { return }
        let updated = items[idx].updating(status: status, heldByNetwork: heldByNet)
        items[idx] = updated
        broadcast(.taskUpdated(updated))
    }
}

// MARK: - FakeProgressStore

public actor FakeProgressStore: ProgressStore {
    private var latest: [String: TaskProgress] = [:]
    private var dirtyIDs: Set<String> = []

    public init() {}

    public func update(_ progress: TaskProgress) async {
        latest[progress.taskID] = progress
        dirtyIDs.insert(progress.taskID)
    }

    public func updateBatch(_ items: [TaskProgress]) async {
        for item in items {
            latest[item.taskID] = item
            dirtyIDs.insert(item.taskID)
        }
    }

    public func snapshot() async -> [String: TaskProgress] {
        latest
    }

    public func consumeDirtySnapshot() async -> [String: TaskProgress] {
        var delta: [String: TaskProgress] = [:]
        for id in dirtyIDs {
            if let value = latest[id] {
                delta[id] = value
            }
        }
        dirtyIDs.removeAll()
        return delta
    }

    public func remove(taskID: String) async {
        latest.removeValue(forKey: taskID)
        dirtyIDs.remove(taskID)
    }
}

// MARK: - FakeBackgroundTransfer & FakeNetGuard

public actor FakeBackgroundTransfer: BackgroundTransfer {
    public init() {}

    public func beginContinuedProcessing(taskID: String, title: String) async {}
    public func updateContinuedProgress(taskID: String, completedBytes: Int64, totalBytes: Int64) async {}
    public func endContinuedProcessing(taskID: String, success: Bool) async {}

    public func prepareHandoff(taskID: String) async throws -> [BackgroundChunkRange] {
        []
    }

    public func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) async {
        completionHandler()
    }

    public func reconcilePendingChunks() async throws -> Int {
        0
    }

    public func reconcilePendingChunks(forTaskID taskID: String) async throws -> Int {
        0
    }

    public func handleAppDidEnterBackground(
        activeTaskIDs: [String],
        isExpired: (@Sendable () -> Bool)?,
        onPauseTask: @escaping @Sendable (String) async -> Void
    ) async {}

    public func cancelAndReclaim(taskID: String, flushCompleted: Bool) async -> Bool {
        false
    }

    public func reclaimAllToForeground() async -> [String] {
        []
    }

    public func isContinuedProcessingActive(for taskID: String) async -> Bool {
        false
    }
}

public actor FakeNetGuard: NetGuard {
    public var policy: MeteredNetworkPolicy
    private var state: NetworkPathState
    private var declinedCellularPrompt: Bool = false

    public init(policy: MeteredNetworkPolicy = .ask, state: NetworkPathState = .wifi) {
        self.policy = policy
        self.state = state
    }

    public var isBlocked: Bool {
        switch policy {
        case .allow:
            return false
        case .ask, .wifiOnly:
            return state == .cellular || state == .constrained
        }
    }

    public var allowsCellularAccess: Bool {
        policy == .allow
    }

    public var hasDeclinedCellularPrompt: Bool {
        declinedCellularPrompt
    }

    public func currentState() async -> NetworkPathState {
        state
    }

    public func setPolicy(_ policy: MeteredNetworkPolicy) async {
        if self.policy != policy {
            declinedCellularPrompt = false
        }
        self.policy = policy
    }

    public func setState(_ state: NetworkPathState) async {
        self.state = state
        if state == .wifi {
            declinedCellularPrompt = false
        }
    }

    public func recordCellularDeclined() async {
        declinedCellularPrompt = true
    }

    public func clearCellularDeclined() async {
        declinedCellularPrompt = false
    }

    public func stateStream() async -> AsyncStream<NetworkPathState> {
        let current = state
        return AsyncStream { continuation in
            continuation.yield(current)
            continuation.finish()
        }
    }
}

// MARK: - FakeMediaSaver & FakeLibrary

public struct FakePhotoDeleter: PhotoDeleting {
    public init() {}
    public func requestAccess() async -> PhotoDeleteAccess { .full }
    public func lookup(_ ids: [String]) async -> [String: Bool] { Dictionary(ids.map { ($0, true) }, uniquingKeysWith: { $1 }) }
    public func delete(_ ids: [String]) async throws {}
}

public struct FakeMediaSaver: MediaSaver {
    public init() {}

    public func safeFilename(_ rawTitle: String, maxLength: Int) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?*\"<>|\n\r\t")
        let cleaned = rawTitle.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.isEmpty ? "media" : cleaned
        return String(base.prefix(max(1, maxLength)))
    }

    public func saveVideo(fileURL: URL, suggestedFilename: String, destination: SaveDestination) async throws -> SavedMediaResult {
        let uri = destination == .files ? fileURL.absoluteString : "photos://stub-\(UUID().uuidString)"
        let whereLabel = destination == .files ? "「文件」App / 链接解析下载器" : "系统相册"
        return SavedMediaResult(primaryURI: uri, secondaryFileURL: nil, locationDescription: whereLabel, fileSizeBytes: 0)
    }

    public func saveGallery(
        files: [URL],
        livePhotoPairs: [LivePhotoPairPath],
        albumTitle: String?
    ) async throws -> SavedMediaResult {
        SavedMediaResult(primaryURI: "photos://stub-gallery", secondaryFileURL: nil, locationDescription: "系统相册", fileSizeBytes: 0)
    }

    public func saveExtra(fileURL: URL, category: ExtraFileCategory, filename: String) async throws -> URL {
        fileURL
    }

    public func resolveAsset(savedURI: String) async -> ResolvedMediaAsset {
        if savedURI.hasPrefix("photos://") {
            return .photoLibrary(localIdentifier: String(savedURI.dropFirst("photos://".count)))
        }
        if let url = URL(string: savedURI), url.isFileURL {
            return .localFile(url)
        }
        return .missing
    }
}

public actor FakeLibrary: Library {
    private var history: [HistoryItem]
    private var parseList: [ParseRecord]
    private var sectionList: [LibrarySection]
    private var nextID: Int64 = 100
    private var outputs: [Int64: [SavedOutput]] = [:]

    public init(
        history: [HistoryItem] = [],
        parseRecords: [ParseRecord] = [],
        sections: [LibrarySection] = [],
        outputs: [Int64: [SavedOutput]] = [:]
    ) {
        self.history = history
        self.outputs = outputs
        self.parseList = parseRecords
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

    public func recordDownload(mediaKey: String, optionIndex: Int, savedURI: String, sizeBytes: Int64, qualitySuffix: String, outputs: [SavedOutput]?) async throws {
        nextID += 1
        let item = HistoryItem(
            id: nextID,
            title: "记录 \(mediaKey)",
            platform: "B站",
            sourceURL: "",
            savedURI: savedURI,
            sizeBytes: sizeBytes,
            quality: qualitySuffix
        )
        history.insert(item, at: 0)
        self.outputs[nextID] = outputs
    }

    public func historyOutputs(ids: [Int64]) async throws -> [Int64: [SavedOutput]] {
        outputs.filter { ids.contains($0.key) }
    }

    public func historyDetails(id: Int64, mediaInfoJSON: String, locationLabel: String) async throws -> [HistoryDetailRow] {
        [
            HistoryDetailRow(label: "保存位置", value: locationLabel, kind: "path")
        ]
    }

    public func renameHistory(id: Int64, title: String) async throws {
        guard let idx = history.firstIndex(where: { $0.id == id }) else { return }
        let old = history[idx]
        history[idx] = HistoryItem(
            id: old.id,
            title: title.isEmpty ? old.originalTitle : title,
            platform: old.platform,
            sourceURL: old.sourceURL,
            savedURI: old.savedURI,
            sizeBytes: old.sizeBytes,
            createdAt: old.createdAt,
            sectionID: old.sectionID,
            exists: old.exists,
            originalTitle: old.originalTitle,
            uploader: old.uploader,
            quality: old.quality,
            kind: old.kind,
            itemCount: old.itemCount
        )
    }

    public func moveHistory(id: Int64, sectionID: Int64?) async throws {
        guard let idx = history.firstIndex(where: { $0.id == id }) else { return }
        let old = history[idx]
        history[idx] = HistoryItem(
            id: old.id,
            title: old.title,
            platform: old.platform,
            sourceURL: old.sourceURL,
            savedURI: old.savedURI,
            sizeBytes: old.sizeBytes,
            createdAt: old.createdAt,
            sectionID: sectionID,
            exists: old.exists,
            originalTitle: old.originalTitle,
            uploader: old.uploader,
            quality: old.quality,
            kind: old.kind,
            itemCount: old.itemCount
        )
    }

    public func deleteHistory(id: Int64) async throws {
        history.removeAll { $0.id == id }
    }

    public func clearHistory() async throws {
        history.removeAll()
    }

    public func addParseRecord(
        kind: SectionKind,
        parseKey: String,
        title: String,
        platform: String,
        uploader: String,
        sourceURL: String,
        summaryInfo: String,
        count: Int,
        sizeBytes: Int64
    ) async throws -> Int64 {
        nextID += 1
        let rec = ParseRecord(
            id: nextID,
            kind: kind,
            parseKey: parseKey,
            title: title,
            platform: platform,
            uploader: uploader,
            sourceURL: sourceURL,
            summaryInfo: summaryInfo,
            count: count,
            sizeBytes: sizeBytes
        )
        parseList.removeAll { $0.parseKey == parseKey }
        parseList.insert(rec, at: 0)
        return rec.id
    }

    public func listParseRecords(query: String, kind: SectionKind?, sectionID: Int64?, limit: Int) async -> [ParseRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return Array(parseList.filter { rec in
            let matchesKind = kind == nil || rec.kind == kind
            let matchesSection = sectionID == nil || rec.sectionID == sectionID
            let matchesQuery = trimmed.isEmpty
                || rec.title.localizedCaseInsensitiveContains(trimmed)
                || rec.platform.localizedCaseInsensitiveContains(trimmed)
            return matchesKind && matchesSection && matchesQuery
        }.prefix(limit))
    }

    public func parseCounts() async -> ParseRecordCounts {
        ParseRecordCounts(
            all: parseList.count,
            video: parseList.filter { $0.kind == .video }.count,
            pan: parseList.filter { $0.kind == .pan }.count,
            downloads: history.count
        )
    }

    public func renameParseRecord(id: Int64, title: String) async throws {
        guard let idx = parseList.firstIndex(where: { $0.id == id }) else { return }
        let old = parseList[idx]
        parseList[idx] = ParseRecord(
            id: old.id,
            kind: old.kind,
            parseKey: old.parseKey,
            title: title.isEmpty ? old.originalTitle : title,
            originalTitle: old.originalTitle,
            platform: old.platform,
            uploader: old.uploader,
            sourceURL: old.sourceURL,
            summaryInfo: old.summaryInfo,
            count: old.count,
            sizeBytes: old.sizeBytes,
            createdAt: old.createdAt,
            sectionID: old.sectionID
        )
    }

    public func moveParseRecord(id: Int64, sectionID: Int64?) async throws {
        guard let idx = parseList.firstIndex(where: { $0.id == id }) else { return }
        let old = parseList[idx]
        parseList[idx] = ParseRecord(
            id: old.id,
            kind: old.kind,
            parseKey: old.parseKey,
            title: old.title,
            originalTitle: old.originalTitle,
            platform: old.platform,
            uploader: old.uploader,
            sourceURL: old.sourceURL,
            summaryInfo: old.summaryInfo,
            count: old.count,
            sizeBytes: old.sizeBytes,
            createdAt: old.createdAt,
            sectionID: sectionID
        )
    }

    public func deleteParseRecord(id: Int64) async throws {
        parseList.removeAll { $0.id == id }
    }

    public func clearParseRecords(kind: SectionKind?) async throws {
        if let kind {
            parseList.removeAll { $0.kind == kind }
        } else {
            parseList.removeAll()
        }
    }

    public func sections() async -> [LibrarySection] {
        sectionList
    }

    public func createSection(name: String, iconName: String, kind: SectionKind) async throws -> Int64 {
        nextID += 1
        let sec = LibrarySection(id: nextID, name: name, iconName: iconName, kind: kind, itemCount: 0)
        sectionList.append(sec)
        return sec.id
    }

    public func updateSection(id: Int64, name: String, iconName: String) async throws {
        guard let idx = sectionList.firstIndex(where: { $0.id == id }) else { return }
        let old = sectionList[idx]
        sectionList[idx] = LibrarySection(
            id: old.id,
            name: name,
            iconName: iconName,
            kind: old.kind,
            itemCount: old.itemCount,
            isBuiltin: old.isBuiltin,
            isHidden: old.isHidden
        )
    }

    public func setSectionHidden(id: Int64, hidden: Bool) async throws {
        guard let idx = sectionList.firstIndex(where: { $0.id == id }) else { return }
        let old = sectionList[idx]
        sectionList[idx] = LibrarySection(
            id: old.id,
            name: old.name,
            iconName: old.iconName,
            kind: old.kind,
            itemCount: old.itemCount,
            isBuiltin: old.isBuiltin,
            isHidden: hidden
        )
    }

    public func deleteSection(id: Int64) async throws -> Bool {
        guard let idx = sectionList.firstIndex(where: { $0.id == id }), !sectionList[idx].isBuiltin else { return false }
        sectionList.remove(at: idx)
        return true
    }
}

// MARK: - FakeHostServices, FakeAuthService, FakeCoreUpdateService, FakeHelpService, FakePreferencesStore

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

public actor FakeAuthService: AuthService {
    private var bili = BiliAccountStatus(loggedIn: false)
    private var sites: [CookieSiteStatus] = []

    public init() {}

    public func biliStatus() async -> BiliAccountStatus { bili }

    public func startBiliQR(outputPNGURL: URL) async throws -> URL { outputPNGURL }

    public func pollBiliQR() async -> QRLoginPollStatus {
        QRLoginPollStatus(state: .waiting, message: "等待扫码")
    }

    public func saveBiliCookies(cookieHeader: String) async throws -> BiliAccountStatus {
        bili = BiliAccountStatus(loggedIn: cookieHeader.contains("SESSDATA"), name: "预览用户", isVIP: true, vipLabel: "大会员")
        return bili
    }

    public func logoutBili() async -> BiliAccountStatus {
        bili = BiliAccountStatus(loggedIn: false)
        return bili
    }

    public func cookieSites() async -> [CookieSiteStatus] { sites }

    public func importCookiesFile(at fileURL: URL) async throws -> [String] {
        let site = CookieSiteStatus(site: "youtube.com", displayName: "YouTube", cookieCount: 12, ageDays: 0)
        sites.removeAll { $0.site == site.site }
        sites.append(site)
        return ["YouTube"]
    }

    public func saveSiteCookies(site: String, cookiesByDomain: [String: [String: String]]) async throws -> [CookieSiteStatus] {
        let count = cookiesByDomain.values.reduce(0) { $0 + $1.count }
        sites.removeAll { $0.site == site }
        sites.append(CookieSiteStatus(site: site, displayName: site, cookieCount: count, ageDays: 0))
        return sites
    }

    public func clearCookies(site: String?) async throws -> [CookieSiteStatus] {
        if let site, !site.isEmpty {
            sites.removeAll { $0.site == site }
        } else {
            sites.removeAll()
        }
        return sites
    }

    public func checkAllLogins(force: Bool) async -> [String: LoginCheckResult] {
        Dictionary(uniqueKeysWithValues: sites.map { ($0.site, LoginCheckResult(state: .ok, text: "有效")) })
    }

    public func testLogin(site: String) async -> LoginCheckResult {
        LoginCheckResult(state: .saved, text: "已保存")
    }
}

public actor FakeCoreUpdateService: CoreUpdateService {
    public init() {}

    public func info() async -> CoreUpdateInfo {
        CoreUpdateInfo(currentVersion: "2026.12.12", bundledVersion: "2026.12.12")
    }

    public func checkLatest(channel: CoreUpdateChannel) async throws -> CoreLatestCheck {
        CoreLatestCheck(latestVersion: "2026.12.12", hasUpdate: false, isUpToDate: true)
    }

    public func installUpdate(
        channel: CoreUpdateChannel,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> CoreUpdateResult {
        onProgress(1.0)
        return CoreUpdateResult(oldVersion: "2026.12.12", newVersion: "2026.12.12", updated: false, pendingRestart: false)
    }

    public func resetOverride() async throws {}

    public func checkAppUpdate(currentVersion: String, buildVersion: String? = nil) async throws -> AppReleaseInfo {
        AppReleaseInfo(version: "")
    }
}

public struct FakeHelpService: HelpService {
    public init() {}

    public func loadHelpGuide() async throws -> HelpGuideContent {
        HelpGuideContent(
            tour: [HelpGuideEntry(title: "快速粘贴", body: "点击首页「粘贴」按钮即可直接读取剪贴板链接。")],
            usage: [HelpGuideEntry(title: "下载与保存", body: "默认保存到相册或「文件」App 的「链接解析下载器」目录。")],
            faq: [HelpGuideEntry(title: "无法解析怎么办", body: "可尝试更新解析内核或导入网站登录信息。")]
        )
    }
}

public actor FakePreferencesStore: PreferencesStore {
    private var current: AppPreferences

    public init(initial: AppPreferences = AppPreferences()) {
        self.current = initial
    }

    public func load() async -> AppPreferences {
        current
    }

    public func save(_ preferences: AppPreferences) async {
        current = preferences
    }
}

// MARK: - CoreServices Preview Presets

public extension CoreServices {
    /// Empty-state services for launch and SwiftUI Previews.
    static var emptyPreview: CoreServices {
        let previewRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-preview", isDirectory: true)
        return CoreServices(
            paths: .temporary(root: previewRoot),
            pythonRuntime: FakePythonRuntime(),
            parseService: FakeParseService(),
            downloadStore: FakeDownloadStore(),
            downloadQueue: FakeDownloadQueue(),
            progressStore: FakeProgressStore(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: FakeNetGuard(),
            mediaSaver: FakeMediaSaver(),
            library: FakeLibrary(),
            hostServices: FakeHostServices(),
            authService: FakeAuthService(),
            coreUpdateService: FakeCoreUpdateService(),
            helpService: FakeHelpService(),
            preferencesStore: FakePreferencesStore()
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
                sectionID: 1,
                quality: "1080P"
            )
        ]
        let sampleSections = [
            LibrarySection(id: 1, name: "收藏视频", iconName: "folder", kind: .video, itemCount: 1),
            LibrarySection(id: 2, name: "常用网盘", iconName: "externaldrive", kind: .pan, itemCount: 0)
        ]
        let previewRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-preview", isDirectory: true)
        return CoreServices(
            paths: .temporary(root: previewRoot),
            pythonRuntime: FakePythonRuntime(),
            parseService: FakeParseService(),
            downloadStore: FakeDownloadStore(initialTasks: [sampleTask]),
            downloadQueue: FakeDownloadQueue(initialTasks: [sampleTask]),
            progressStore: FakeProgressStore(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: FakeNetGuard(),
            mediaSaver: FakeMediaSaver(),
            library: FakeLibrary(history: sampleHistory, sections: sampleSections),
            hostServices: FakeHostServices(),
            authService: FakeAuthService(),
            coreUpdateService: FakeCoreUpdateService(),
            helpService: FakeHelpService(),
            preferencesStore: FakePreferencesStore()
        )
    }
}
