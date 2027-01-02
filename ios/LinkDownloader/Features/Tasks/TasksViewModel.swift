import CoreKit
import Foundation
import Observation
import PanKit

/// Unified task source discriminator for `TasksView` (video + pan + Telegram).
enum UnifiedTaskSource: String, Sendable, Equatable {
    case video
    case pan
}

/// Filter tabs on `TasksView`.
enum TasksFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case active = "进行中"
    case finished = "已完成"

    var id: String { rawValue }
}

/// Per-row `@Observable` model so 4 Hz progress updates invalidate ONLY the affected row (PLAN.md §6 / §15.2).
@Observable
@MainActor
final class TaskRowModel: Identifiable {
    let id: String
    let rawTaskID: String
    let source: UnifiedTaskSource
    var title: String
    var platform: String
    var detailLabel: String
    var statusLabel: String
    var downloadStatus: DownloadStatus?
    var panStatus: PanTaskStatus?
    var isActive: Bool
    var isPaused: Bool
    var isFailed: Bool
    var isCompleted: Bool
    var isCancellable: Bool
    var heldByNetwork: Bool
    var fractionCompleted: Double
    var downloadedBytes: Int64
    var totalBytes: Int64?
    var speedBytesPerSecond: Int64
    var stageLabel: String
    var savedURI: String?
    var savedWhere: String?
    var note: String?
    var errorMessage: String?

    init(record: DownloadTaskRecord) {
        self.id = "video:\(record.id)"
        self.rawTaskID = record.id
        self.source = .video
        self.title = record.title
        self.platform = record.platform
        self.detailLabel = Self.buildVideoDetailLabel(record)
        self.statusLabel = Self.videoStatusLabel(for: record)
        self.downloadStatus = record.status
        self.panStatus = nil
        self.isActive = record.status.isActive
        self.isPaused = record.status == .paused
        self.isFailed = record.status == .failed
        self.isCompleted = record.status == .done
        self.isCancellable = record.status.isCancellable
        self.heldByNetwork = record.heldByNetwork
        self.downloadedBytes = record.downloadedBytes
        self.totalBytes = record.totalBytes
        if record.status == .done {
            self.fractionCompleted = 1
        } else if record.status == .merging || record.status == .converting || record.status == .burning {
            self.fractionCompleted = 0
        } else if let total = record.totalBytes, total > 0 {
            self.fractionCompleted = min(max(Double(record.downloadedBytes) / Double(total), 0), 1)
        } else {
            self.fractionCompleted = 0
        }
        self.speedBytesPerSecond = 0
        self.stageLabel = record.status.localizedLabel
        self.savedURI = record.savedURI
        self.savedWhere = record.savedWhere
        self.note = record.note
        self.errorMessage = record.errorMessage
    }

    init(panTask: PanTask) {
        self.id = "pan:\(panTask.id)"
        self.rawTaskID = panTask.id
        self.source = .pan
        self.title = panTask.name
        self.platform = panTask.provider.displayName
        self.detailLabel = panTask.fileCount > 0 ? "\(panTask.fileCount) 个文件" : panTask.provider.displayName
        self.statusLabel = Self.panStatusLabel(for: panTask)
        self.downloadStatus = nil
        self.panStatus = panTask.status
        self.isActive = panTask.isActive
        self.isPaused = panTask.status == .paused
        self.isFailed = panTask.status == .failed
        self.isCompleted = panTask.status == .completed
        self.isCancellable = panTask.isActive
        self.heldByNetwork = false
        self.fractionCompleted = panTask.fractionCompleted
        self.downloadedBytes = panTask.downloadedBytes
        self.totalBytes = panTask.totalBytes > 0 ? panTask.totalBytes : nil
        self.speedBytesPerSecond = panTask.speedBytesPerSecond
        self.stageLabel = panTask.phase.isEmpty ? Self.panStatusLabel(for: panTask) : panTask.phase
        self.savedURI = panTask.filePath.isEmpty ? nil : URL(fileURLWithPath: panTask.filePath).absoluteString
        self.savedWhere = panTask.saveDirectory.isEmpty ? nil : panTask.saveDirectory
        self.note = panTask.verified.isEmpty ? nil : "已校验 \(panTask.verified)"
        self.errorMessage = panTask.errorMessage.isEmpty ? nil : panTask.errorMessage
    }

    var needsPhotoConfirmation: Bool {
        source == .video && isFailed && errorMessage == MediaSaverError.photoCommitUncertain.localizedDescription
    }

    var isCancelled: Bool {
        downloadStatus == .cancelled
    }

    var isFinishing: Bool {
        downloadStatus == .finishing
    }

    var isIndeterminate: Bool {
        guard let downloadStatus else { return false }
        switch downloadStatus {
        case .converting, .saving, .finishing:
            return true
        default:
            return false
        }
    }

    var isPausable: Bool {
        switch source {
        case .video:
            return downloadStatus == .queued
                || downloadStatus == .running
                || downloadStatus == .backgroundDownloading
        case .pan:
            return isActive
        }
    }

    var shareFileURL: URL? {
        guard isCompleted, let savedURI, let url = URL(string: savedURI), url.isFileURL else {
            return nil
        }
        return url
    }

    /// Updates row state in place without mutating unchanged properties (prevents redundant SwiftUI invalidations).
    func update(from record: DownloadTaskRecord) {
        let nextDetail = Self.buildVideoDetailLabel(record)
        let nextStatusLabel = Self.videoStatusLabel(for: record)
        let statusChanged = downloadStatus != record.status
        let isPostProcessProgressStage = record.status == .merging
            || record.status == .converting
            || record.status == .burning
        let nextFraction: Double
        if record.status == .done {
            nextFraction = 1
        } else if isPostProcessProgressStage {
            nextFraction = statusChanged ? 0 : fractionCompleted
        } else if let total = record.totalBytes, total > 0 {
            nextFraction = min(max(Double(record.downloadedBytes) / Double(total), 0), 1)
        } else {
            nextFraction = fractionCompleted
        }

        if title != record.title { title = record.title }
        if platform != record.platform { platform = record.platform }
        if detailLabel != nextDetail { detailLabel = nextDetail }
        if statusLabel != nextStatusLabel { statusLabel = nextStatusLabel }
        if statusChanged { downloadStatus = record.status }
        if isActive != record.status.isActive {
            // A late progress sample received while paused belongs to the previous run.
            if !isActive && speedBytesPerSecond != 0 { speedBytesPerSecond = 0 }
            isActive = record.status.isActive
        }
        if isPaused != (record.status == .paused) { isPaused = (record.status == .paused) }
        if isFailed != (record.status == .failed) { isFailed = (record.status == .failed) }
        if isCompleted != (record.status == .done) { isCompleted = (record.status == .done) }
        if isCancellable != record.status.isCancellable { isCancellable = record.status.isCancellable }
        if heldByNetwork != record.heldByNetwork { heldByNetwork = record.heldByNetwork }
        if downloadedBytes != record.downloadedBytes && record.downloadedBytes > 0 { downloadedBytes = record.downloadedBytes }
        if totalBytes != record.totalBytes, record.totalBytes != nil { totalBytes = record.totalBytes }
        if abs(fractionCompleted - nextFraction) > 0.0001 { fractionCompleted = nextFraction }
        if (!record.status.isActive || (statusChanged && isPostProcessProgressStage)) && speedBytesPerSecond != 0 {
            speedBytesPerSecond = 0
        }
        if stageLabel != record.status.localizedLabel && (!record.status.isActive || statusChanged) {
            stageLabel = record.status.localizedLabel
        }
        if savedURI != record.savedURI { savedURI = record.savedURI }
        if savedWhere != record.savedWhere { savedWhere = record.savedWhere }
        if note != record.note { note = record.note }
        if errorMessage != record.errorMessage { errorMessage = record.errorMessage }
    }

    func update(from panTask: PanTask) {
        let nextDetail = panTask.fileCount > 0 ? "\(panTask.fileCount) 个文件" : panTask.provider.displayName
        let nextStatusLabel = Self.panStatusLabel(for: panTask)
        let nextSavedURI = panTask.filePath.isEmpty ? nil : URL(fileURLWithPath: panTask.filePath).absoluteString
        let nextSavedWhere = panTask.saveDirectory.isEmpty ? nil : panTask.saveDirectory
        let nextNote = panTask.verified.isEmpty ? nil : "已校验 \(panTask.verified)"
        let nextError = panTask.errorMessage.isEmpty ? nil : panTask.errorMessage
        let nextTotal = panTask.totalBytes > 0 ? panTask.totalBytes : nil

        if title != panTask.name { title = panTask.name }
        if platform != panTask.provider.displayName { platform = panTask.provider.displayName }
        if detailLabel != nextDetail { detailLabel = nextDetail }
        if statusLabel != nextStatusLabel { statusLabel = nextStatusLabel }
        if panStatus != panTask.status { panStatus = panTask.status }
        if isActive != panTask.isActive { isActive = panTask.isActive }
        if isPaused != (panTask.status == .paused) { isPaused = (panTask.status == .paused) }
        if isFailed != (panTask.status == .failed) { isFailed = (panTask.status == .failed) }
        if isCompleted != (panTask.status == .completed) { isCompleted = (panTask.status == .completed) }
        if isCancellable != panTask.isActive { isCancellable = panTask.isActive }
        if abs(fractionCompleted - panTask.fractionCompleted) > 0.0001 { fractionCompleted = panTask.fractionCompleted }
        if downloadedBytes != panTask.downloadedBytes { downloadedBytes = panTask.downloadedBytes }
        if totalBytes != nextTotal { totalBytes = nextTotal }
        if speedBytesPerSecond != panTask.speedBytesPerSecond { speedBytesPerSecond = panTask.speedBytesPerSecond }
        let nextStage = panTask.phase.isEmpty ? nextStatusLabel : panTask.phase
        if stageLabel != nextStage { stageLabel = nextStage }
        if savedURI != nextSavedURI { savedURI = nextSavedURI }
        if savedWhere != nextSavedWhere { savedWhere = nextSavedWhere }
        if note != nextNote { note = nextNote }
        if errorMessage != nextError { errorMessage = nextError }
    }

    func apply(progress: TaskProgress) {
        let clamped = min(max(progress.fractionCompleted, 0), 1)
        if abs(fractionCompleted - clamped) > 0.0001 {
            fractionCompleted = clamped
        }
        if progress.downloadedBytes > 0, downloadedBytes != progress.downloadedBytes {
            downloadedBytes = progress.downloadedBytes
        }
        if let total = progress.totalBytes, total > 0, totalBytes != total {
            totalBytes = total
        }
        if speedBytesPerSecond != progress.speedBytesPerSecond {
            speedBytesPerSecond = progress.speedBytesPerSecond
        }
        if !progress.stageLabel.isEmpty && stageLabel != progress.stageLabel {
            stageLabel = progress.stageLabel
        }
    }

    private static func buildVideoDetailLabel(_ record: DownloadTaskRecord) -> String {
        var parts = [record.savedTag ?? record.optionLabel]
        if let range = record.clipRange {
            parts.append("片段 \(HomeFormatting.clock(range.start))–\(HomeFormatting.clock(range.end))")
        }
        if let picked = record.pickedImageIndices, !picked.isEmpty {
            parts.append("\(picked.count) 张")
        }
        if record.flags.danmaku { parts.append("弹幕版") }
        if record.flags.subtitles { parts.append("+字幕") }
        if record.flags.cover { parts.append("+封面") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func videoStatusLabel(for record: DownloadTaskRecord) -> String {
        if record.status == .paused && record.heldByNetwork {
            return "已暂停 · 等连上 Wi-Fi"
        }
        return record.status.localizedLabel
    }

    private static func panStatusLabel(for task: PanTask) -> String {
        if !task.phase.isEmpty { return task.phase }
        switch task.status {
        case .queued: return "排队中"
        case .running: return "下载中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .failed: return "下载失败"
        }
    }
}

/// ViewModel contract for `TasksView` (owned and completed by WO-05).
@Observable
@MainActor
final class TasksViewModel {
    nonisolated static let defaultTickIntervalNanoseconds: UInt64 = 250_000_000 // 4 Hz (PLAN.md §6)

    private var downloadQueue: any DownloadQueue
    private var progressStore: any ProgressStore
    private var panEngine: any PanEngine
    private var netGuard: any NetGuard
    private var mediaSaver: (any MediaSaver)?

    private var didBindEnvironment = false
    private let tickIntervalNanoseconds: UInt64

    var filter: TasksFilter = .all
    // Display order lives in the array. Keep all matches so progress also reaches
    // duplicate snapshot IDs, while status events still update the first match.
    private var orderedRows: [TaskRowModel] = []
    @ObservationIgnored private var rowsByID: [String: [TaskRowModel]] = [:]
    var rows: [TaskRowModel] {
        get { orderedRows }
        set {
            orderedRows = newValue
            rowsByID = Dictionary(grouping: newValue, by: \.id)
            var count = 0
            var speed: Int64 = 0
            for row in newValue where row.isActive {
                count += 1
                speed += row.speedBytesPerSecond
            }
            if activeCount != count { activeCount = count }
            if totalSpeedBytesPerSecond != speed { totalSpeedBytesPerSecond = speed }
        }
    }
    private(set) var activeCount = 0
    private(set) var totalSpeedBytesPerSecond: Int64 = 0
    var isMeteredPromptPresented: Bool = false
    var isMeteredPromptForced: Bool = false
    var meteredPausedCount: Int = 0
    var networkState: NetworkPathState = .wifi
    var lastToastMessage: String?

    var uncertainPhotoCommitRow: TaskRowModel? {
        rows.first(where: \.needsPhotoConfirmation)
    }

    var uncertainPhotoCommitRowID: String? { uncertainPhotoCommitRow?.id }

    private var declinedCellularPromptLocally: Bool = false
    private(set) var progressTickCount: Int = 0

    private var tickerTask: Task<Void, Never>?
    private var queueEventsTask: Task<Void, Never>?
    private var panEventsTask: Task<Void, Never>?
    private var netGuardTask: Task<Void, Never>?

    init(
        downloadQueue: any DownloadQueue = FakeDownloadQueue(),
        progressStore: any ProgressStore = FakeProgressStore(),
        panEngine: any PanEngine = FakePanEngine(),
        netGuard: any NetGuard = FakeNetGuard(),
        mediaSaver: (any MediaSaver)? = nil,
        tickIntervalNanoseconds: UInt64 = TasksViewModel.defaultTickIntervalNanoseconds
    ) {
        self.downloadQueue = downloadQueue
        self.progressStore = progressStore
        self.panEngine = panEngine
        self.netGuard = netGuard
        self.mediaSaver = mediaSaver
        self.tickIntervalNanoseconds = max(50_000_000, tickIntervalNanoseconds)
    }

    func bindIfNeeded(core: CoreServices, panEngine: any PanEngine) {
        guard !didBindEnvironment else { return }
        didBindEnvironment = true
        self.downloadQueue = core.downloadQueue
        self.progressStore = core.progressStore
        self.panEngine = panEngine
        self.netGuard = core.netGuard
        self.mediaSaver = core.mediaSaver
    }

    // MARK: - Derived Properties

    var filteredRows: [TaskRowModel] {
        switch filter {
        case .all:
            return rows
        case .active:
            return rows.filter { $0.isActive || $0.isPaused || $0.isFailed }
        case .finished:
            return rows.filter { $0.isCompleted }
        }
    }

    var heldByNetworkCount: Int {
        rows.filter(\.heldByNetwork).count
    }

    var remainingBytesForHeldTasks: Int64 {
        rows.filter { $0.heldByNetwork || $0.isPaused }.reduce(0) { sum, row in
            guard let total = row.totalBytes, total > row.downloadedBytes else { return sum }
            return sum + (total - row.downloadedBytes)
        }
    }

    var canPauseAll: Bool {
        rows.contains(where: \.isPausable)
    }

    var canResumeAll: Bool {
        rows.contains(where: \.isPaused)
    }

    var hasFinishedRows: Bool {
        rows.contains { $0.isCompleted || $0.isCancelled }
    }

    // MARK: - Loading & Incremental Row Merging (Zero Redraw of Unchanged Rows)

    /// False until both lists were read once after launch; until then an empty page means nothing.
    private(set) var hasLoaded = false
    /// Why the cloud drive tasks could not be listed. Their rows keep the last known state.
    private(set) var panListError: String?

    /// Before the engine is ready, saved tasks are not back yet and cloud drive tasks can't be listed.
    func reload(engineReady: Bool = true) async {
        let videoTasks = await downloadQueue.tasks()
        let panTasks = await readPanTasks(engineReady: engineReady)
        mergeRows(videoTasks: videoTasks, panTasks: panTasks)
        if engineReady { hasLoaded = true }
        networkState = await netGuard.currentState()
    }

    /// Starts the <= 4 Hz UI progress polling loop (PLAN.md §6).
    func startProgressTicker() {
        guard tickerTask == nil else { return }
        let interval = tickIntervalNanoseconds
        tickerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled, let self else { break }
                if self.activeCount > 0 {
                    self.progressTickCount += 1
                    await self.applyDirtyProgress()
                }
            }
        }
    }

    func stopProgressTicker() {
        tickerTask?.cancel()
        tickerTask = nil
    }

    /// Subscribes to DownloadQueue, PanEngine, and NetGuard async event streams.
    /// Stream consumption and irrelevant-event filtering run off the main actor so 4 Hz `.progress`
    /// and scan events (already relayed to `ProgressStore` by `PanEngineSeam`) never wake `@MainActor`.
    func startObserving() {
        guard queueEventsTask == nil && panEventsTask == nil && netGuardTask == nil else { return }

        let queue = downloadQueue
        queueEventsTask = Task.detached(priority: .utility) { [weak self] in
            let stream = await queue.events()
            for await event in stream {
                guard !Task.isCancelled else { break }
                await MainActor.run { [weak self] in
                    self?.handleQueueEvent(event)
                }
            }
        }

        let pan = panEngine
        panEventsTask = Task.detached(priority: .utility) { [weak self] in
            let stream = await pan.events()
            for await event in stream {
                guard !Task.isCancelled else { break }
                guard case .tasksUpdated = event else { continue }
                await MainActor.run { [weak self] in
                    self?.handlePanEvent(event)
                }
            }
        }

        let guardService = netGuard
        netGuardTask = Task.detached(priority: .utility) { [weak self] in
            let stream = await guardService.stateStream()
            for await state in stream {
                guard !Task.isCancelled else { break }
                await self?.handleNetworkStateChange(state)
            }
        }
    }

    func stopObserving() {
        queueEventsTask?.cancel()
        queueEventsTask = nil
        panEventsTask?.cancel()
        panEventsTask = nil
        netGuardTask?.cancel()
        netGuardTask = nil
    }

    func applyDirtyProgress() async {
        let dirty = await progressStore.consumeDirtySnapshot()
        guard !dirty.isEmpty else { return }
        var speedDelta: Int64 = 0
        for (key, progress) in dirty {
            // A key may itself be a raw ID with a prefix. Qualified values
            // win over raw fallbacks regardless of dictionary iteration order.
            for id in [key, "video:\(key)", "pan:\(key)"] {
                guard id == key || dirty[id] == nil, let matches = rowsByID[id] else { continue }
                for row in matches {
                    let previous = row.speedBytesPerSecond
                    row.apply(progress: progress)
                    if row.isActive { speedDelta += row.speedBytesPerSecond - previous }
                }
            }
        }
        if speedDelta != 0 { totalSpeedBytesPerSecond += speedDelta }
    }

    // MARK: - Single-Row Actions

    func pause(row: TaskRowModel) async {
        guard row.isPausable else { return }
        switch row.source {
        case .video:
            await downloadQueue.pause(taskID: row.rawTaskID, reason: .user)
            await reloadVideoOnly()
        case .pan:
            try? await panEngine.pause(taskID: row.rawTaskID)
            await reloadPanOnly()
        }
    }

    func resume(row: TaskRowModel, bypassMeteredGuard: Bool = false) async {
        if !bypassMeteredGuard && row.heldByNetwork {
            let state = await netGuard.currentState()
            let blocked = await netGuard.isBlocked
            let policy = await netGuard.policy
            if (state == .cellular || state == .constrained) && blocked && policy == .ask {
                meteredPausedCount = max(1, heldByNetworkCount)
                isMeteredPromptForced = true
                isMeteredPromptPresented = true
                return
            }
        }
        switch row.source {
        case .video:
            await downloadQueue.resume(taskID: row.rawTaskID, bypassMeteredGuard: bypassMeteredGuard)
            await reloadVideoOnly()
        case .pan:
            try? await panEngine.resume(taskID: row.rawTaskID)
            await reloadPanOnly()
        }
    }

    func cancel(row: TaskRowModel) async {
        // PLAN.md §15.2: `finishing` status disallows cancellation.
        guard row.isCancellable || row.isPaused || row.isFailed else { return }
        switch row.source {
        case .video:
            await downloadQueue.cancel(taskID: row.rawTaskID)
            await progressStore.remove(taskID: row.id)
            await reloadVideoOnly()
        case .pan:
            try? await panEngine.removeMany(taskIDs: [row.rawTaskID], deleteFile: false)
            await progressStore.remove(taskID: row.id)
            removeRows(ids: [row.id])
        }
    }

    func retry(row: TaskRowModel) async {
        switch row.source {
        case .video:
            await downloadQueue.retry(taskID: row.rawTaskID)
            await reloadVideoOnly()
        case .pan:
            try? await panEngine.resume(taskID: row.rawTaskID)
            await reloadPanOnly()
        }
    }

    func resolvePhotosSave(row: TaskRowModel, choice: PhotosSaveChoice) async {
        guard row.needsPhotoConfirmation else { return }
        await downloadQueue.resolvePhotosSave(taskID: row.rawTaskID, choice: choice)
        await reloadVideoOnly()
    }

    func remove(row: TaskRowModel) async {
        guard !row.isActive else { return }
        switch row.source {
        case .video:
            await downloadQueue.remove(taskID: row.rawTaskID)
        case .pan:
            try? await panEngine.removeMany(taskIDs: [row.rawTaskID], deleteFile: false)
        }
        await progressStore.remove(taskID: row.id)
        removeRows(ids: [row.id])
    }

    // MARK: - Batch & Metered Guard Actions

    func pauseAll() async {
        await downloadQueue.pauseAll(reason: .user)
        try? await panEngine.pauseAll()
        await reload()
    }

    func resumeAll() async {
        let state = await netGuard.currentState()
        let blocked = await netGuard.isBlocked
        let policy = await netGuard.policy
        if (state == .cellular || state == .constrained) && blocked && policy == .ask {
            meteredPausedCount = max(1, rows.filter(\.isPaused).count)
            isMeteredPromptForced = true
            isMeteredPromptPresented = true
            return
        }

        await downloadQueue.resumeHeldByNetwork()
        for row in rows where row.source == .video && row.isPaused && !row.heldByNetwork {
            await downloadQueue.resume(taskID: row.rawTaskID, bypassMeteredGuard: false)
        }
        try? await panEngine.resumeAll()
        await reload()
    }

    func clearFinished() async {
        await downloadQueue.clearFinished()
        try? await panEngine.clearCompleted()
        await reload()
    }

    func allowCellularAndResumeAll() async {
        declinedCellularPromptLocally = false
        await netGuard.clearCellularDeclined()
        await netGuard.setPolicy(.allow)
        await downloadQueue.resumeHeldByNetwork()
        for row in rows where row.source == .video && row.isPaused {
            await downloadQueue.resume(taskID: row.rawTaskID, bypassMeteredGuard: true)
        }
        try? await panEngine.resumeAll()
        isMeteredPromptPresented = false
        isMeteredPromptForced = false
        meteredPausedCount = 0
        await reload()
    }

    func waitForWiFi() async {
        isMeteredPromptPresented = false
        isMeteredPromptForced = false
        declinedCellularPromptLocally = true
        await netGuard.recordCellularDeclined()
        if activeCount > 0 {
            await downloadQueue.pauseAll(reason: .meteredNetwork)
            if !didBindEnvironment { _ = try? await panEngine.pauseForSystem() }
            await reload()
        }
    }

    func resolveOpenAsset(for row: TaskRowModel) async -> ResolvedMediaAsset {
        guard let savedURI = row.savedURI, !savedURI.isEmpty else { return .missing }
        if let mediaSaver {
            return await mediaSaver.resolveAsset(savedURI: savedURI)
        }
        if savedURI.hasPrefix("photos://") {
            return .photoLibrary(localIdentifier: String(savedURI.dropFirst("photos://".count)))
        }
        if let url = URL(string: savedURI), url.isFileURL {
            let exists = await Task.detached(priority: .utility) {
                FileManager.default.fileExists(atPath: url.path)
            }.value
            return exists ? .localFile(url) : .missing
        }
        return .missing
    }

    // MARK: - Internal Stream Handlers

    func handleNetworkStateChange(_ state: NetworkPathState) async {
        networkState = state
        let policy = await netGuard.policy
        switch state {
        case .cellular, .constrained:
            guard policy != .allow else { return }
            let pausableCount = rows.filter(\.isPausable).count
            if pausableCount > 0 {
                await downloadQueue.pauseAll(reason: .meteredNetwork)
                if !didBindEnvironment { _ = try? await panEngine.pauseForSystem() }
                await reload()
            }
            let guardDeclined = await netGuard.hasDeclinedCellularPrompt
            let declined = declinedCellularPromptLocally || guardDeclined
            if policy == .ask && !declined && (pausableCount > 0 || heldByNetworkCount > 0) {
                meteredPausedCount = max(pausableCount, heldByNetworkCount)
                isMeteredPromptForced = false
                isMeteredPromptPresented = true
            }
        case .wifi:
            declinedCellularPromptLocally = false
            isMeteredPromptPresented = false
            isMeteredPromptForced = false
            if heldByNetworkCount > 0 {
                await downloadQueue.resumeHeldByNetwork()
                await reload()
            }
            // The bound app checks both background and network holds centrally.
            if !didBindEnvironment, await netGuard.currentState() == .wifi {
                try? await panEngine.resumeSystemPaused()
                await reload()
            }
        case .offline:
            break
        }
    }

    private func presentAutomaticMeteredPromptIfAllowed(pausedCount: Int) async {
        let state = await netGuard.currentState()
        guard state == .cellular || state == .constrained else {
            isMeteredPromptPresented = false
            isMeteredPromptForced = false
            return
        }
        let policy = await netGuard.policy
        guard policy == .ask else { return }
        let guardDeclined = await netGuard.hasDeclinedCellularPrompt
        let declined = declinedCellularPromptLocally || guardDeclined
        guard !declined else { return }
        meteredPausedCount = max(pausedCount, heldByNetworkCount)
        isMeteredPromptForced = false
        isMeteredPromptPresented = true
    }

    func handleQueueEvent(_ event: DownloadQueueEvent) {
        switch event {
        case .snapshot(let records):
            mergeRows(videoTasks: records)
        case .taskUpdated(let record):
            upsertVideoRow(record)
        case .taskRemoved(let id):
            removeRows(ids: ["video:\(id)"])
        case .taskCompleted(let record, let toastMessage):
            upsertVideoRow(record)
            if !toastMessage.isEmpty {
                lastToastMessage = toastMessage
            }
        case .meteredGuardTriggered(let pausedCount):
            Task { @MainActor [weak self] in
                await self?.presentAutomaticMeteredPromptIfAllowed(pausedCount: pausedCount)
            }
        }
    }

    func handlePanEvent(_ event: PanEngineEvent) {
        switch event {
        case .tasksUpdated(let updated, let removedIDs):
            if !removedIDs.isEmpty {
                removeRows(ids: Set(removedIDs.map { "pan:\($0)" }))
            }
            for task in updated {
                if let row = rowsByID["pan:\(task.id)"]?.first {
                    updateRow(row) { row.update(from: task) }
                } else {
                    insertRow(TaskRowModel(panTask: task))
                }
            }
        default:
            break
        }
    }

    private func reloadVideoOnly() async {
        let videoTasks = await downloadQueue.tasks()
        mergeRows(videoTasks: videoTasks)
    }

    private func reloadPanOnly() async {
        mergeRows(panTasks: await readPanTasks())
    }

    private func readPanTasks(engineReady: Bool = true) async -> [PanTask]? {
        do {
            let tasks = try await panEngine.listTasks()
            panListError = nil
            return tasks
        } catch {
            if engineReady, !Task.isCancelled { panListError = error.localizedDescription }
            return nil
        }
    }

    // A nil source keeps its current rows. Match repeated IDs by occurrence
    // so two positions in a snapshot never reuse the same object.
    private func mergeRows(videoTasks: [DownloadTaskRecord]? = nil, panTasks: [PanTask]? = nil) {
        var nextRows: [TaskRowModel] = []
        nextRows.reserveCapacity(max(rows.count, (videoTasks?.count ?? 0) + (panTasks?.count ?? 0)))
        var offsets: [String: Int] = [:]
        func takeRow(_ key: String) -> TaskRowModel? {
            guard let matches = rowsByID[key] else { return nil }
            let offset = offsets[key, default: 0]
            guard offset < matches.count else { return nil }
            offsets[key] = offset + 1
            return matches[offset]
        }

        if let videoTasks {
            for record in videoTasks {
                if let existing = takeRow("video:\(record.id)") {
                    updateRow(existing) { existing.update(from: record) }
                    nextRows.append(existing)
                } else {
                    nextRows.append(TaskRowModel(record: record))
                }
            }
        } else {
            nextRows.append(contentsOf: rows.filter { $0.source == .video })
        }
        if let panTasks {
            for task in panTasks {
                if let existing = takeRow("pan:\(task.id)") {
                    updateRow(existing) { existing.update(from: task) }
                    nextRows.append(existing)
                } else {
                    nextRows.append(TaskRowModel(panTask: task))
                }
            }
        } else {
            nextRows.append(contentsOf: rows.filter { $0.source == .pan })
        }
        if !rows.elementsEqual(nextRows, by: { $0 === $1 }) {
            rows = nextRows
        }
    }

    private func upsertVideoRow(_ record: DownloadTaskRecord) {
        let key = "video:\(record.id)"
        if let existing = rowsByID[key]?.first {
            updateRow(existing) { existing.update(from: record) }
        } else {
            insertRow(TaskRowModel(record: record))
        }
    }

    private func updateRow(_ row: TaskRowModel, mutation: () -> Void) {
        let wasActive = row.isActive
        let oldSpeed = wasActive ? row.speedBytesPerSecond : 0
        mutation()
        if wasActive != row.isActive { activeCount += row.isActive ? 1 : -1 }
        let newSpeed = row.isActive ? row.speedBytesPerSecond : 0
        if oldSpeed != newSpeed { totalSpeedBytesPerSecond += newSpeed - oldSpeed }
    }

    private func insertRow(_ row: TaskRowModel) {
        rowsByID[row.id] = [row]
        if row.source == .video {
            orderedRows.insert(row, at: 0)
        } else {
            orderedRows.append(row)
        }
        if row.isActive {
            activeCount += 1
            if row.speedBytesPerSecond != 0 { totalSpeedBytesPerSecond += row.speedBytesPerSecond }
        }
    }

    private func removeRows(ids: Set<String>) {
        for id in ids {
            guard let removed = rowsByID.removeValue(forKey: id) else { continue }
            for row in removed where row.isActive {
                activeCount -= 1
                if row.speedBytesPerSecond != 0 { totalSpeedBytesPerSecond -= row.speedBytesPerSecond }
            }
        }
        orderedRows.removeAll { ids.contains($0.id) }
    }
}
