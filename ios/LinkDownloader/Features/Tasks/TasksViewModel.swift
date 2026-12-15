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
        self.detailLabel = record.savedTag ?? record.optionLabel
        self.statusLabel = record.status.localizedLabel
        self.isActive = record.status.isActive
        self.isPaused = record.status == .paused
        self.isFailed = record.status == .failed
        self.isCompleted = record.status == .done
        self.isCancellable = record.status.isCancellable
        self.heldByNetwork = record.heldByNetwork
        self.downloadedBytes = record.downloadedBytes
        self.totalBytes = record.totalBytes
        if let total = record.totalBytes, total > 0 {
            self.fractionCompleted = min(max(Double(record.downloadedBytes) / Double(total), 0), 1)
        } else {
            self.fractionCompleted = record.status == .done ? 1 : 0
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
        self.statusLabel = panTask.phase.isEmpty ? panTask.status.rawValue : panTask.phase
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
        self.stageLabel = panTask.phase
        self.savedURI = panTask.filePath.isEmpty ? nil : URL(fileURLWithPath: panTask.filePath).absoluteString
        self.savedWhere = panTask.saveDirectory.isEmpty ? nil : panTask.saveDirectory
        self.note = panTask.verified.isEmpty ? nil : "已校验 \(panTask.verified)"
        self.errorMessage = panTask.errorMessage.isEmpty ? nil : panTask.errorMessage
    }

    func apply(progress: TaskProgress) {
        fractionCompleted = progress.fractionCompleted
        downloadedBytes = progress.downloadedBytes
        if let total = progress.totalBytes, total > 0 {
            totalBytes = total
        }
        speedBytesPerSecond = progress.speedBytesPerSecond
        if !progress.stageLabel.isEmpty {
            stageLabel = progress.stageLabel
        }
    }
}

/// ViewModel contract for `TasksView` (owned and completed by WO-05).
@Observable
@MainActor
final class TasksViewModel {
    private let downloadQueue: any DownloadQueue
    private let progressStore: any ProgressStore
    private let panEngine: any PanEngine
    private let netGuard: any NetGuard

    var filter: TasksFilter = .all
    var rows: [TaskRowModel] = []
    var totalSpeedBytesPerSecond: Int64 = 0
    var isMeteredPromptPresented: Bool = false

    private var tickerTask: Task<Void, Never>?

    init(
        downloadQueue: any DownloadQueue = FakeDownloadQueue(),
        progressStore: any ProgressStore = FakeProgressStore(),
        panEngine: any PanEngine = FakePanEngine(),
        netGuard: any NetGuard = FakeNetGuard()
    ) {
        self.downloadQueue = downloadQueue
        self.progressStore = progressStore
        self.panEngine = panEngine
        self.netGuard = netGuard
    }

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

    var activeCount: Int {
        rows.filter(\.isActive).count
    }

    func reload() async {
        let videoTasks = await downloadQueue.tasks()
        let panTasks = (try? await panEngine.listTasks()) ?? []
        rows = videoTasks.map(TaskRowModel.init(record:)) + panTasks.map(TaskRowModel.init(panTask:))
        recomputeTotalSpeed()
    }

    /// Starts the <= 4 Hz UI progress polling loop (PLAN.md §6).
    func startProgressTicker() {
        guard tickerTask == nil else { return }
        tickerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { break }
                if self.activeCount > 0 {
                    await self.applyDirtyProgress()
                }
            }
        }
    }

    func stopProgressTicker() {
        tickerTask?.cancel()
        tickerTask = nil
    }

    func applyDirtyProgress() async {
        let dirty = await progressStore.consumeDirtySnapshot()
        guard !dirty.isEmpty else { return }
        for row in rows {
            if let update = dirty[row.id] ?? dirty[row.rawTaskID] {
                row.apply(progress: update)
            }
        }
        recomputeTotalSpeed()
    }

    func pause(row: TaskRowModel) async {
        switch row.source {
        case .video:
            await downloadQueue.pause(taskID: row.rawTaskID, reason: .user)
        case .pan:
            try? await panEngine.pause(taskID: row.rawTaskID)
        }
        await reload()
    }

    func resume(row: TaskRowModel, bypassMeteredGuard: Bool = false) async {
        switch row.source {
        case .video:
            await downloadQueue.resume(taskID: row.rawTaskID, bypassMeteredGuard: bypassMeteredGuard)
        case .pan:
            try? await panEngine.resume(taskID: row.rawTaskID)
        }
        await reload()
    }

    func cancel(row: TaskRowModel) async {
        switch row.source {
        case .video:
            await downloadQueue.cancel(taskID: row.rawTaskID)
        case .pan:
            try? await panEngine.removeMany(taskIDs: [row.rawTaskID], deleteFile: false)
        }
        await reload()
    }

    func retry(row: TaskRowModel) async {
        switch row.source {
        case .video:
            await downloadQueue.retry(taskID: row.rawTaskID)
        case .pan:
            try? await panEngine.resume(taskID: row.rawTaskID)
        }
        await reload()
    }

    func remove(row: TaskRowModel) async {
        switch row.source {
        case .video:
            await downloadQueue.remove(taskID: row.rawTaskID)
        case .pan:
            try? await panEngine.removeMany(taskIDs: [row.rawTaskID], deleteFile: false)
        }
        await reload()
    }

    func clearFinished() async {
        await downloadQueue.clearFinished()
        try? await panEngine.clearCompleted()
        await reload()
    }

    func allowCellularAndResumeAll() async {
        await netGuard.setPolicy(.allow)
        await downloadQueue.resumeHeldByNetwork()
        try? await panEngine.resumeAll()
        isMeteredPromptPresented = false
        await reload()
    }

    private func recomputeTotalSpeed() {
        totalSpeedBytesPerSecond = rows.reduce(0) { $0 + ($1.isActive ? $1.speedBytesPerSecond : 0) }
    }
}
