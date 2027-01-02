import Foundation

/// Closure-based bridge into `MediaKit` (`Muxer`, `TSRemuxer`, `GifMaker`, `ClipReader`, `DanmakuComposer`),
/// keeping `CoreKit` and `MediaKit` free of circular dependencies (PLAN.md §15.2 / WO-02).
public struct MediaPostProcessor: Sendable {
    public typealias MergeHandler = @Sendable (
        _ videoURL: URL,
        _ audioURL: URL,
        _ outputURL: URL,
        _ onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL

    public typealias TSCheckHandler = @Sendable (_ fileURL: URL) -> Bool
    public typealias TSRemuxHandler = @Sendable (_ inputURL: URL, _ outputURL: URL) async throws -> URL
    public typealias GifHandler = @Sendable (
        _ sourceVideoURL: URL,
        _ outputGIFURL: URL,
        _ maxBytes: Int,
        _ onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (url: URL, note: String)

    public typealias ClipHandler = @Sendable (
        _ record: DownloadTaskRecord,
        _ handle: String,
        _ range: TimeRangeSeconds,
        _ workDir: URL,
        _ onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> ClipPostProcessOutput?

    /// A whole download still owes the requested clip or audio extraction.
    public struct ExportPlan: Codable, Sendable {
        public let range: TimeRangeSeconds?
        public let duration: Double
        public let video: Bool
        public let audio: Bool

        public init(range: TimeRangeSeconds?, duration: Double, video: Bool, audio: Bool) {
            self.range = range
            self.duration = duration
            self.video = video
            self.audio = audio
        }
    }

    public typealias LocalExportHandler = @Sendable (
        _ source: URL, _ target: URL, _ range: TimeRangeSeconds?, _ requireAudio: Bool
    ) async throws -> ExportPlan
    public typealias VerifyHandler = @Sendable (URL, ExportPlan) async throws -> Void

    public typealias DanmakuBurnHandler = @Sendable (
        _ videoURL: URL,
        _ layoutJSONURL: URL,
        _ outputURL: URL,
        _ fps: Int,
        _ areaPercent: Int,
        _ onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (url: URL, note: String)

    public struct ClipPostProcessOutput: Sendable {
        public let outputURL: URL
        public let title: String
        public let tag: String
        public let optionIndex: Int
        public let fileExtension: String
        public let note: String

        public init(
            outputURL: URL,
            title: String,
            tag: String,
            optionIndex: Int,
            fileExtension: String = "mp4",
            note: String = ""
        ) {
            self.outputURL = outputURL
            self.title = title
            self.tag = tag
            self.optionIndex = optionIndex
            self.fileExtension = fileExtension
            self.note = note
        }
    }

    public var merge: MergeHandler
    /// A silent video of one picture (photo, sound, target), as long as the sound.
    public var photoMovie: MergeHandler?
    public var isMPEGTS: TSCheckHandler
    public var remuxTS: TSRemuxHandler
    public var makeGIF: GifHandler
    public var exportClip: ClipHandler?
    public var exportLocal: LocalExportHandler?
    public var verifyExport: VerifyHandler?
    public var burnDanmaku: DanmakuBurnHandler?

    public init(
        merge: @escaping MergeHandler = { try await MediaPostProcessor.defaultMerge(videoURL: $0, audioURL: $1, outputURL: $2, onProgress: $3) },
        photoMovie: MergeHandler? = nil,
        isMPEGTS: @escaping TSCheckHandler = { MediaPostProcessor.defaultIsMPEGTS(fileURL: $0) },
        remuxTS: @escaping TSRemuxHandler = { try await MediaPostProcessor.defaultRemuxTS(inputURL: $0, outputURL: $1) },
        makeGIF: @escaping GifHandler = { try await MediaPostProcessor.defaultMakeGIF(sourceVideoURL: $0, outputGIFURL: $1, maxBytes: $2, onProgress: $3) },
        exportClip: ClipHandler? = nil,
        exportLocal: LocalExportHandler? = nil,
        verifyExport: VerifyHandler? = nil,
        burnDanmaku: DanmakuBurnHandler? = nil
    ) {
        self.merge = merge
        self.photoMovie = photoMovie
        self.isMPEGTS = isMPEGTS
        self.remuxTS = remuxTS
        self.makeGIF = makeGIF
        self.exportClip = exportClip
        self.exportLocal = exportLocal
        self.verifyExport = verifyExport
        self.burnDanmaku = burnDanmaku
    }

    public static let passthrough = MediaPostProcessor()

    public static func defaultMerge(
        videoURL: URL,
        audioURL: URL,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            if fm.fileExists(atPath: outputURL.path) {
                try fm.removeItem(at: outputURL)
            }
            try fm.copyItem(at: videoURL, to: outputURL)
            onProgress(1.0)
            return outputURL
        }.value
    }

    public static func defaultIsMPEGTS(fileURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return fileURL.pathExtension.lowercased() == "ts"
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 564), data.count >= 377 else {
            return fileURL.pathExtension.lowercased() == "ts"
        }
        return data[0] == 0x47 && data[188] == 0x47 && data[376] == 0x47
    }

    public static func defaultRemuxTS(inputURL: URL, outputURL: URL) async throws -> URL {
        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            if fm.fileExists(atPath: outputURL.path) {
                try fm.removeItem(at: outputURL)
            }
            try fm.copyItem(at: inputURL, to: outputURL)
            return outputURL
        }.value
    }

    public static func defaultMakeGIF(
        sourceVideoURL: URL,
        outputGIFURL: URL,
        maxBytes: Int,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (url: URL, note: String) {
        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            if fm.fileExists(atPath: outputGIFURL.path) {
                try fm.removeItem(at: outputGIFURL)
            }
            try fm.copyItem(at: sourceVideoURL, to: outputGIFURL)
            onProgress(1.0)
            return (outputGIFURL, "")
        }.value
    }
}

/// Persistent download queue actor enforcing `DownloadStateMachine`, bounded concurrency (1–3, default 2),
/// restart recovery, NetGuard pausing/resuming, media post-processing, saving, history logging,
/// work-directory cleanup (`isExcludedFromBackup = true`), and local notifications (PLAN.md §7 / §15.2).
public actor LiveDownloadQueue: DownloadQueue {
    public typealias AvailableDiskSpaceProvider = @Sendable (URL) -> Int64?

    private static let readyArtifactManifestName = ".merged_ready.json"
    /// Minimum estimated size (50 MB) that counts as a long download warranting a
    /// foreground notification permission prompt before the user switches away.
    public static let longDownloadNotificationByteThreshold: Int64 = 50 * 1024 * 1024
    /// Minimum media duration (5 minutes) that counts as a long download when size is unknown.
    public static let longDownloadNotificationDurationThreshold: Double = 300
    /// Minimum interval between post-processing progress dispatches (~4 Hz max).
    private static let postProcessProgressMinIntervalSeconds: CFAbsoluteTime = 0.25
    /// Maximum estimated task size (150 MB) eligible for inline merge/save during a bounded
    /// ~25 s background `URLSession` wake. Larger tasks defer merging to foreground app open.
    public static let maxInlineBackgroundFinishBytes: Int64 = 150 * 1024 * 1024
    private static let backgroundReadyToMergeNote = "已下载完成，打开 App 即可快速合并保存"

    private let store: any DownloadStore
    private let progressStore: any ProgressStore
    private let pythonRuntime: any PythonRuntime
    private let mediaSaver: any MediaSaver
    private let library: any Library
    private let backgroundTransfer: any BackgroundTransfer
    private let netGuard: any NetGuard
    private let preferencesStore: any PreferencesStore
    private let paths: StoragePaths
    private let postProcessor: MediaPostProcessor
    private let notifier: any NotificationDelivering
    private let availableDiskSpace: AvailableDiskSpaceProvider
    private let maxConcurrencyOverride: Int?
    private let maxInlineBackgroundFinishBytesLimit: Int64

    // Never repopulate from GRDB. A previous process may have used the same parse:N for another item.
    // If disk pressure prevents committing the manifest, keep the exact fallback
    // selection in this process. Re-entering Python with the original index can erase it.
    private var pendingCheckpoints: [String: (artifact: ReadyMergedArtifact, inputs: [URL])] = [:]
    private var liveHandles: [String: (key: String, option: MediaOption?, owner: ParseResultOwner)] = [:]

    private func handoffSelection(_ id: String) -> LiveBackgroundTransfer.HandoffSelection? {
        guard let handle = liveHandles[id], let record = tasksByID[id] else { return nil }
        return (handle.key, record.optionIndex, record.workDirectory)
    }
    private var tasksByID: [String: DownloadTaskRecord] = [:]
    private var orderedIDs: [String] = [] // newest first
    // A slot covers both launch preflight and the worker, including all actor suspensions.
    private var workerSlots: [String: UUID] = [:]
    private var runningHandles: [String: Task<Void, Never>] = [:]
    private var stopSignals: [String: Int] = [:] // on their way to Python
    private var pausingIDs: Set<String> = []
    private var cancellingIDs: Set<String> = []
    private var backgroundHandingOffIDs: Set<String> = []
    /// The user's last stop request for each task. Every automatic step checks it again after waiting, and only
    /// a new action by the user clears it. `pausingIDs` and `cancellingIDs` only track the worker's progress.
    private enum UserStop { case pause, cancel }
    private var userStops: [String: UserStop] = [:]
    /// Photo videos being made. `ForegroundRetry` holds them while the app is away and goes on when it is back.
    private var waitsForForeground: Set<String> = []
    private var didWireBackgroundTransfer = false
    private var didRequestNotificationAuthorization = false
    private var lastContinuedProgressReportAt: [String: CFAbsoluteTime] = [:]
    private var continuations: [UUID: AsyncStream<DownloadQueueEvent>.Continuation] = [:]
    private var netGuardObserverTask: Task<Void, Never>?

    public init(
        store: any DownloadStore,
        progressStore: any ProgressStore,
        pythonRuntime: any PythonRuntime,
        mediaSaver: any MediaSaver,
        library: any Library,
        backgroundTransfer: any BackgroundTransfer,
        netGuard: any NetGuard,
        preferencesStore: any PreferencesStore,
        paths: StoragePaths = .live(),
        postProcessor: MediaPostProcessor = .passthrough,
        notifier: any NotificationDelivering = LocalNotifier(),
        maxConcurrentDownloads: Int? = nil,
        availableDiskSpace: @escaping AvailableDiskSpaceProvider = { LiveDownloadQueue.defaultAvailableDiskSpace(at: $0) },
        maxInlineBackgroundFinishBytes: Int64 = LiveDownloadQueue.maxInlineBackgroundFinishBytes
    ) {
        self.store = store
        self.progressStore = progressStore
        self.pythonRuntime = pythonRuntime
        self.mediaSaver = mediaSaver
        self.library = library
        self.backgroundTransfer = backgroundTransfer
        self.netGuard = netGuard
        self.preferencesStore = preferencesStore
        self.paths = paths
        self.postProcessor = postProcessor
        self.notifier = notifier
        self.availableDiskSpace = availableDiskSpace
        self.maxInlineBackgroundFinishBytesLimit = max(0, maxInlineBackgroundFinishBytes)
        if let maxConcurrentDownloads {
            self.maxConcurrencyOverride = min(max(maxConcurrentDownloads, 1), 3)
        } else {
            self.maxConcurrencyOverride = nil
        }

        if let liveTransfer = backgroundTransfer as? LiveBackgroundTransfer {
            self.didWireBackgroundTransfer = true
            liveTransfer.setForegroundReclaimEligibility { [weak self] taskID in
                await self?.liveHandles[taskID] != nil
            }
            liveTransfer.setTier3PauseHandler { [weak self] taskID in
                await self?.pauseAndWait(taskID: taskID)
            }
            liveTransfer.setRefusalHandler { [weak self] in await self?.settleRefusedHandoff($0) }
            liveTransfer.setHandoffCheck { [weak self] in await self?.isHandoffWanted($0) ?? false }
            liveTransfer.setHandoffDroppedHandler { [weak self] in await self?.takeBackDroppedHandoff($0) }
            liveTransfer.setFollowedDownloadEndHandler { [weak self] in await self?.finishFollowedDownload($0) }
            liveTransfer.setHandoffSelectionProvider { [weak self] id in
                await self?.handoffSelection(id)
            }
            liveTransfer.setHandoffSuspendHandler { [weak self] taskID in
                await self?.suspendForBackgroundHandoff(taskID: taskID) ?? true
            }
            liveTransfer.setReconciliationCompletionHandler { [weak self] taskIDs, waitForCompletion in
                await self?.resumeAfterBackgroundReconciliation(taskIDs: taskIDs, waitForCompletion: waitForCompletion)
            }
        }
    }

    deinit {
        netGuardObserverTask?.cancel()
        for handle in runningHandles.values {
            handle.cancel()
        }
        for continuation in continuations.values {
            continuation.finish()
        }
    }

    // MARK: - DownloadQueue Protocol

    public func tasks() async -> [DownloadTaskRecord] {
        orderedTasks()
    }

    public func enqueue(
        media: ParsedMedia,
        optionIndex: Int,
        flags: DownloadFlags,
        clipRange: TimeRangeSeconds?,
        pickedImageIndices: [Int]?
    ) async throws -> DownloadTaskRecord {
        ensureNetGuardObserverStarted()
        wireBackgroundTransferIfNeeded()

        let opt = media.options.indices.contains(optionIndex) ? media.options[optionIndex] : nil
        var flags = flags
        flags.hasDanmakuSource = media.hasDanmaku && opt?.kind == .video ? true : nil
        let baseLabel = opt?.label ?? "默认清晰度"
        let id = UUID().uuidString
        let workDirURL = paths.workDirectory(forTaskID: id)
        let now = Date()

        let record = DownloadTaskRecord(
            id: id,
            title: media.title,
            platform: media.platform,
            optionLabel: baseLabel,
            status: .queued,
            flags: flags,
            errorMessage: nil,
            createdAt: now,
            mediaKey: media.videoKey ?? "",
            sourceURL: media.sourceURL,
            optionIndex: optionIndex,
            savedTag: opt?.tag ?? baseLabel,
            clipRange: clipRange,
            pickedImageIndices: pickedImageIndices?.sorted(),
            heldByNetwork: false,
            exemptFromNetworkGuard: false,
            workDirectory: workDirURL.path,
            downloadedBytes: 0,
            totalBytes: opt?.sizeBytes,
            savedURI: nil,
            savedWhere: nil,
            note: nil,
            updatedAt: now,
            optionResolution: opt?.resolution
        )

        try await store.upsertTask(record)
        liveHandles[id] = (media.key, opt, media.parseOwner)
        tasksByID[record.id] = record
        orderedIDs.insert(record.id, at: 0)
        broadcast(.taskUpdated(record))

        if Self.shouldRequestNotificationAuthorizationOnEnqueue(
            media: media,
            option: opt,
            flags: flags,
            clipRange: clipRange
        ) {
            requestNotificationAuthorizationIfNeeded()
        }

        await scheduleNextIfNeeded()
        return tasksByID[record.id] ?? record
    }

    /// Writes down what the user asked for. The network must not restart a task the user stopped.
    private func recordUserStop(_ stop: UserStop, taskID: String) async {
        userStops[taskID] = stop
        if let record = tasksByID[taskID], record.heldByNetwork || stop == .pause {
            let updated = record.updating(heldByNetwork: false, pausedByUser: stop == .pause)
            tasksByID[taskID] = updated
            await persistCurrent(updated)
        }
    }

    public func pause(taskID: String, reason: PauseReason) async {
        guard var current = tasksByID[taskID] else { return }
        if reason == .meteredNetwork && current.exemptFromNetworkGuard {
            return
        }
        // Would stay paused after the return. Nothing is written meanwhile, so the system may suspend the app.
        if reason == .backgroundSuspended, waitsForForeground.contains(taskID) { return }
        // A pause never replaces a cancel, and an automatic pause never replaces the user's.
        guard userStops[taskID] != .cancel, reason == .user || userStops[taskID] == nil else { return }
        // Only pause queued or active cancellable stages (never `.finishing`).
        guard DownloadStateMachine.canTransition(from: current.status, to: .paused) else {
            return
        }
        if reason == .user {
            await recordUserStop(.pause, taskID: taskID)
            guard userStops[taskID] == .pause, let latest = tasksByID[taskID],
                  DownloadStateMachine.canTransition(from: latest.status, to: .paused) else { return }
            current = latest
        }

        // No worker is left to finish this pause, so nothing may wait for one.
        if current.status == .paused { return }

        let heldByNet = (reason == .meteredNetwork) ? true : current.heldByNetwork

        if current.status == .queued || (current.status == .running && runningHandles[taskID] == nil) {
            await persistTransition(
                taskID: taskID,
                to: .paused,
                heldByNetwork: heldByNet
            )
            return
        }

        if current.status == .backgroundDownloading {
            pausingIDs.insert(taskID)
            backgroundHandingOffIDs.remove(taskID)
            await stopBackgroundDownload(taskID)
            pausingIDs.remove(taskID)
            guard let latest = tasksByID[taskID],
                  DownloadStateMachine.canTransition(from: latest.status, to: .paused),
                  !cancellingIDs.contains(taskID) else {
                return
            }
            let downloadedFromProgress = await latestProgressDownloadedBytes(for: taskID, baseline: latest.downloadedBytes)
            await persistTransition(
                taskID: taskID,
                to: .paused,
                heldByNetwork: userStops[taskID] == nil && (reason == .meteredNetwork || latest.heldByNetwork),
                downloadedBytes: downloadedFromProgress
            )
            await progressStore.remove(taskID: taskID)
            return
        }

        // Currently running / post-processing: mark pausing, stop Python, and cancel the worker task.
        pausingIDs.insert(taskID)
        backgroundHandingOffIDs.remove(taskID)
        if heldByNet != current.heldByNetwork {
            let updated = current.updating(heldByNetwork: heldByNet)
            tasksByID[taskID] = updated
            await persistCurrent(updated)
        }
        await stopWorker(taskID)
    }

    /// Stops the system download for a pause. Without a live selection it keeps its rows and plan: they are all that
    /// is left to go on with it, or to merge and save a finished one. The same goes for one whose parts could not be
    /// put together, for example because the disk is full.
    private func stopBackgroundDownload(_ taskID: String) async {
        if liveHandles[taskID] == nil {
            _ = try? await backgroundTransfer.reconcilePendingChunks(forTaskID: taskID)
            if let chunks = try? await store.fetchChunks(taskID: taskID, states: nil), !chunks.isEmpty,
               chunks.allSatisfy({ $0.state == .completed || $0.state == .reconciled }) { return }
            await backgroundTransfer.holdSystemDownload(taskID: taskID)
            return
        }
        _ = await backgroundTransfer.cancelAndReclaim(taskID: taskID, flushCompleted: true)
    }

    private func isFinishedWithoutSelection(_ taskID: String) async -> Bool {
        guard liveHandles[taskID] == nil,
              let chunks = try? await store.fetchChunks(taskID: taskID, states: nil) else { return false }
        return LiveBackgroundTransfer.isReconciled(taskID: taskID, chunks: chunks, paths: paths)
    }

    /// The signal to Python only names the task, so no new worker of this task may start before it has arrived.
    @discardableResult
    private func stopWorker(_ taskID: String) async -> Task<Void, Never>? {
        let handle = runningHandles[taskID]
        stopSignals[taskID, default: 0] += 1
        await pythonRuntime.cancelTask(taskID: taskID)
        handle?.cancel()
        stopSignals[taskID] = stopSignals[taskID].flatMap { $0 > 1 ? $0 - 1 : nil }
        if tasksByID[taskID]?.status == .queued { await scheduleNextIfNeeded() }
        return handle
    }

    public func resume(taskID: String, bypassMeteredGuard: Bool) async {
        ensureNetGuardObserverStarted()
        wireBackgroundTransferIfNeeded()
        _ = await transitionToQueuedForForeground(
            taskID: taskID,
            allowBackgroundDownloading: false,
            byUser: true,
            bypassMeteredGuard: bypassMeteredGuard,
            scheduleImmediately: true
        )
    }

    public func cancel(taskID: String) async {
        guard let current = tasksByID[taskID] else { return }
        // Hard invariant: `.finishing` cannot be cancelled (`DownloadStatus.finishing.isCancellable == false`).
        guard DownloadStateMachine.canTransition(from: current.status, to: .cancelled) else {
            return
        }

        pausingIDs.remove(taskID)
        backgroundHandingOffIDs.remove(taskID)
        cancellingIDs.insert(taskID)
        await recordUserStop(.cancel, taskID: taskID)

        // Cancel any active or residual background `URLSession` tasks before cleaning `workDir`
        // so in-flight background delegates cannot recreate files after `rm -rf`.
        _ = await backgroundTransfer.cancelAndReclaim(taskID: taskID, flushCompleted: false)

        guard let latest = tasksByID[taskID],
              DownloadStateMachine.canTransition(from: latest.status, to: .cancelled) else {
            cancellingIDs.remove(taskID)
            userStops.removeValue(forKey: taskID)
            return
        }

        if let handle = runningHandles[taskID] {
            if latest.status == .paused || latest.status == .queued {
                // Worker already stopped (the user may even have resumed the task) and is finishing teardown;
                // drain its slot so we finalize `.cancelled` and clean up work artifacts below.
                await handle.value
            } else {
                await stopWorker(taskID)
                // Worker will observe `cancellingIDs` and finalize `.cancelled` + cleanup.
                return
            }
        }

        await persistTransition(taskID: taskID, to: .cancelled, heldByNetwork: false, errorMessage: "已取消")
        await cleanupWorkArtifacts(for: latest)
        await progressStore.remove(taskID: taskID)
        await backgroundTransfer.endContinuedProcessing(taskID: taskID, success: false)
        cancellingIDs.remove(taskID)
    }

    public func retry(taskID: String) async {
        ensureNetGuardObserverStarted()
        wireBackgroundTransferIfNeeded()
        // Without a selection only a finished download can go on. Its parts may not have been put together yet.
        if tasksByID[taskID]?.status == .failed, liveHandles[taskID] == nil {
            _ = try? await backgroundTransfer.reconcilePendingChunks(forTaskID: taskID)
        }
        guard let current = tasksByID[taskID]?.updating(pausedByUser: false) else { return }
        guard current.status == .failed,
              DownloadStateMachine.canTransition(from: current.status, to: .queued) else {
            return
        }

        pausingIDs.remove(taskID)
        cancellingIDs.remove(taskID)
        userStops.removeValue(forKey: taskID)

        let cleared = DownloadTaskRecord(
            id: current.id,
            title: current.title,
            platform: current.platform,
            optionLabel: current.optionLabel,
            status: .queued,
            flags: current.flags,
            errorMessage: nil,
            createdAt: current.createdAt,
            mediaKey: current.mediaKey,
            sourceURL: current.sourceURL,
            optionIndex: current.optionIndex,
            savedTag: current.savedTag,
            clipRange: current.clipRange,
            pickedImageIndices: current.pickedImageIndices,
            heldByNetwork: false,
            exemptFromNetworkGuard: current.exemptFromNetworkGuard,
            workDirectory: current.workDirectory,
            downloadedBytes: current.downloadedBytes,
            totalBytes: current.totalBytes,
            savedURI: current.savedURI,
            savedWhere: current.savedWhere,
            note: nil,
            updatedAt: Date(),
            optionResolution: current.optionResolution
        )
        tasksByID[taskID] = cleared
        await persistCurrent(cleared)

        await scheduleNextIfNeeded()
    }

    private var approvedPhotoRetries: Set<String> = []

    public func resolvePhotosSave(taskID: String, choice: PhotosSaveChoice) async {
        guard let current = tasksByID[taskID], current.needsPhotoConfirmation else { return }
        switch choice {
        case .saveAgain:
            approvedPhotoRetries.insert(taskID)
            await retry(taskID: taskID)
        case .alreadySaved:
            let completed = current.updating(status: .done, clearError: true, savedWhere: "系统相册")
            tasksByID[taskID] = completed
            await persistCurrent(completed)
            guard tasksByID[taskID] == completed else { return }
            broadcast(.taskUpdated(completed))
            await cleanupWorkArtifacts(for: completed)
            await progressStore.remove(taskID: taskID)
        }
    }

    public func remove(taskID: String) async {
        guard let current = tasksByID[taskID], !current.status.isActive else { return }
        _ = await backgroundTransfer.cancelAndReclaim(taskID: taskID, flushCompleted: false)
        guard let latest = tasksByID[taskID], !latest.status.isActive else { return }
        tasksByID.removeValue(forKey: taskID)
        orderedIDs.removeAll { $0 == taskID }
        try? await store.deleteTask(id: taskID)
        await cleanupWorkArtifacts(for: latest)
        await progressStore.remove(taskID: taskID)
        broadcast(.taskRemoved(taskID))
    }

    public func clearFinished() async {
        let finishedIDs = orderedIDs.filter { id in
            guard let status = tasksByID[id]?.status else { return false }
            return status == .done || status == .cancelled
        }
        for id in finishedIDs {
            if let record = tasksByID.removeValue(forKey: id) {
                await cleanupWorkArtifacts(for: record)
            }
            orderedIDs.removeAll { $0 == id }
            try? await store.deleteTask(id: id)
            await progressStore.remove(taskID: id)
            broadcast(.taskRemoved(id))
        }
    }

    /// Suspends an active/queued task for Tier 2 `URLSession` background handoff without
    /// cancelling it or deleting `work/<taskID>/` or `bg_chunks`.
    /// Returns `true` if the task is eligible and transitioned to `.backgroundDownloading`,
    /// or `false` if already `.backgroundDownloading`, paused, being stopped, or in a post-processing/non-pausable stage
    /// (`.merging`, `.converting`, `.burning`, `.saving`, `.finishing`, `.done`, `.cancelled`, `.failed`).
    public func suspendForBackgroundHandoff(taskID: String) async -> Bool {
        if liveHandles[taskID] == nil, tasksByID[taskID]?.status == .queued {
            _ = try? await backgroundTransfer.reconcilePendingChunks(forTaskID: taskID)
        }
        // Nothing left to download: it only waits to be merged and saved.
        if await isFinishedWithoutSelection(taskID) { return false }
        guard let current = tasksByID[taskID] else { return true }
        if current.status == .backgroundDownloading {
            return false
        }
        if current.status.isPostProcessing {
            return false
        }
        guard DownloadStateMachine.canTransition(from: current.status, to: .backgroundDownloading) else {
            return false
        }
        // Nothing to hand over. `waitForStops` lets the worker record the stop after the other tasks had their turn.
        guard !isBeingStopped(taskID) else { return false }

        if current.status == .queued {
            await persistTransition(taskID: taskID, to: .backgroundDownloading)
            // Without a selection there is nothing to hand over again, so a system download still under way goes on.
            guard liveHandles[taskID] == nil else { return true }
            return (try? await store.fetchChunks(taskID: taskID, states: nil))?.isEmpty == true
        }

        backgroundHandingOffIDs.insert(taskID)

        if let handle = await stopWorker(taskID) {
            await handle.value
        } else if tasksByID[taskID]?.status == .running {
            await persistTransition(taskID: taskID, to: .backgroundDownloading)
            backgroundHandingOffIDs.remove(taskID)
        }
        // The user may have paused or cancelled while the worker was stopping.
        return isHandoffWanted(taskID)
    }

    private func isBeingStopped(_ taskID: String) -> Bool {
        userStops[taskID] != nil || tasksByID[taskID]?.flags.pausedByUser == true || pausingIDs.contains(taskID) || cancellingIDs.contains(taskID)
    }

    private func isHandoffWanted(_ taskID: String) -> Bool {
        tasksByID[taskID]?.status == .backgroundDownloading && !isBeingStopped(taskID)
    }

    /// Pauses and resumes may overlap. Makes the system download follow the status the task ended up with.
    private func settleSystemDownload(_ taskID: String) async {
        var goesOn: Bool
        repeat {
            goesOn = isHandoffWanted(taskID)
            if goesOn { _ = await backgroundTransfer.continueSystemDownload(taskID: taskID) }
            else { await backgroundTransfer.holdSystemDownload(taskID: taskID) }
        } while goesOn != isHandoffWanted(taskID)
    }

    /// The handoff ended without a system download, for example because the user came back at once.
    private func takeBackDroppedHandoff(_ taskID: String) async {
        await transitionToQueuedForForeground(
            taskID: taskID, allowBackgroundDownloading: true, allowPaused: false,
            bypassMeteredGuard: false, scheduleImmediately: true)
    }

    /// Saves a system download that ended while the app is open, or lets it fail if parts are missing.
    private func finishFollowedDownload(_ taskID: String) async {
        guard liveHandles[taskID] == nil else { return }
        await transitionToQueuedForForeground(
            taskID: taskID, allowBackgroundDownloading: true, allowPaused: false,
            bypassMeteredGuard: false, scheduleImmediately: true)
    }

    public func waitForStops(until isExpired: @escaping @Sendable () -> Bool) async {
        while !isExpired(), !pausingIDs.isEmpty || !cancellingIDs.isEmpty {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
    }

    private func pauseAndWait(taskID: String) async {
        await pause(taskID: taskID, reason: .backgroundSuspended)
        await waitAWhileForStops()
    }

    /// Continued processing expired, but there is nothing to hand over. Post-processing has to pause. Any other task
    /// is being stopped, handed over already, or running again because the user came back.
    private func settleRefusedHandoff(_ taskID: String) async {
        if tasksByID[taskID]?.status.isPostProcessing == true { await pauseAndWait(taskID: taskID) }
        await waitAWhileForStops()
    }

    /// The system may suspend the app right after this returns, so give the worker a moment to record the stop.
    private func waitAWhileForStops() async {
        let deadline = ContinuousClock.now + .seconds(5)
        await waitForStops { ContinuousClock.now >= deadline }
    }

    /// Reclaims background-transferred tasks back to foreground multi-connection Python downloads.
    /// Merges externally reclaimed `taskIDs` with all local `.backgroundDownloading` records.
    public func reclaimFromBackground(taskIDs: [String]) async {
        ensureNetGuardObserverStarted()
        wireBackgroundTransferIfNeeded()

        let passedSet = Set(taskIDs)
        var mergedIDs: [String] = []
        var seen: Set<String> = []
        for id in taskIDs where seen.insert(id).inserted {
            mergedIDs.append(id)
        }
        for id in orderedIDs.reversed() {
            if tasksByID[id]?.status == .backgroundDownloading, seen.insert(id).inserted {
                mergedIDs.append(id)
            }
        }
        // The others may have to wait for the system.
        let withSelection = mergedIDs.filter { liveHandles[$0] != nil }
        for (index, taskID) in (withSelection + mergedIDs.filter { liveHandles[$0] == nil }).enumerated() {
            if index > 0, index == withSelection.count { await scheduleNextIfNeeded() }
            guard let current = tasksByID[taskID] else { continue }
            let isEligible = current.status == .backgroundDownloading
                || (passedSet.contains(taskID) && current.status == .paused)
            guard isEligible, DownloadStateMachine.canTransition(from: current.status, to: .queued) else {
                continue
            }

            if current.heldByNetwork, await netGuard.isBlocked {
                if current.status == .backgroundDownloading {
                    await stopBackgroundDownload(taskID)
                    await persistTransition(taskID: taskID, to: .paused, heldByNetwork: true)
                    await progressStore.remove(taskID: taskID)
                }
                continue
            }

            let allowPaused = passedSet.contains(taskID)
            await transitionToQueuedForForeground(
                taskID: taskID,
                allowBackgroundDownloading: true,
                allowPaused: allowPaused,
                bypassMeteredGuard: false,
                scheduleImmediately: false
            )
        }
        await scheduleNextIfNeeded() // also for a finished download that kept waiting for its turn
    }

    /// Automatically resumes tasks whose Tier 2 background `URLSession` chunks finished reconciling
    /// so they complete muxing, saving to Photos/Files, history recording, cleanup, and notification.
    /// During bounded background wakes (`waitForCompletion == true`), tasks larger than
    /// `maxInlineBackgroundFinishBytes` defer merging until the user opens the app to avoid 25 s truncation.
    public func resumeAfterBackgroundReconciliation(taskIDs: [String], waitForCompletion: Bool = false) async {
        let deadline = ContinuousClock.now + .seconds(25)
        guard !taskIDs.isEmpty else { return }

        if tasksByID.isEmpty {
            let wakingSet = waitForCompletion ? Set(taskIDs) : []
            let persisted: [DownloadTaskRecord]
            if waitForCompletion {
                persisted = ((try? await store.fetchAllTasks()) ?? []).map(paths.relocated)
            } else {
                persisted = await recoveredTasks()
            }
            orderedIDs = []
            for record in persisted {
                if waitForCompletion && !wakingSet.contains(record.id) {
                    let recoveredStatus = DownloadStateMachine.statusAfterAppRestart(
                        from: record.status,
                        hasSavedURI: record.savedURI != nil
                    )
                    tasksByID[record.id] = recoveredStatus == record.status ? record : record.updating(status: recoveredStatus)
                } else {
                    tasksByID[record.id] = record
                }
                orderedIDs.append(record.id)
            }
        }

        wireBackgroundTransferIfNeeded()
        ensureNetGuardObserverStarted()

        var inlineTaskIDs: [String] = []
        for taskID in taskIDs {
            guard let record = tasksByID[taskID], record.flags.pausedByUser != true,
                  record.status == .backgroundDownloading || record.status == .paused else {
                continue
            }
            guard let chunks = try? await store.fetchChunks(taskID: taskID, states: nil),
                  LiveBackgroundTransfer.isReconciled(taskID: taskID, chunks: chunks, paths: paths) else {
                continue
            }
            if record.heldByNetwork, await netGuard.isBlocked {
                continue
            }

            if waitForCompletion {
                let estimatedBytes = await estimatedTaskTotalBytes(for: record)
                if estimatedBytes > maxInlineBackgroundFinishBytesLimit {
                    guard tasksByID[taskID] == record, !hasStopRequest(taskID) else { continue }
                    await markBackgroundReadyToMerge(taskID: taskID, record: record, estimatedBytes: estimatedBytes)
                    continue
                }
            }

            inlineTaskIDs.append(taskID)
        }

        guard !inlineTaskIDs.isEmpty else { return }

        try? await pythonRuntime.start()

        var resumedIDs: [String] = []
        for taskID in inlineTaskIDs {
            if await transitionToQueuedForForeground(
                taskID: taskID,
                allowBackgroundDownloading: true,
                bypassMeteredGuard: false,
                scheduleImmediately: false
            ) {
                resumedIDs.append(taskID)
            }
        }
        if !resumedIDs.isEmpty {
            await scheduleNextIfNeeded()
        }

        guard waitForCompletion, !resumedIDs.isEmpty else { return }

        // Awaiting a detached worker's value cannot be interrupted by group cancellation.
        while ContinuousClock.now < deadline,
              resumedIDs.contains(where: { tasksByID[$0]?.status.isActive == true }) {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return }
        }
    }

    private func recoveredTasks() async -> [DownloadTaskRecord] {
        do {
            return try await store.recoverTaskSnapshot().map(paths.relocated)
        } catch {
            // A failed reset can still leave a readable queue.
            return ((try? await store.fetchAllTasks()) ?? []).map(paths.relocated)
        }
    }

    public func recoverAfterLaunch() async {
        // A background wake may already be finishing downloads in this process. Their records here are the current
        // ones; the recovery below marks them as interrupted.
        func working() -> Set<String> {
            Set(tasksByID.values.filter { workerSlots[$0.id] != nil || $0.status == .queued }.map(\.id))
        }
        let before = working()
        let persisted = await recoveredTasks()
        let kept = tasksByID.filter { before.union(working()).contains($0.key) }
        let removed = before.subtracting(kept.keys)
        let known = Set(persisted.map(\.id))
        orderedIDs = orderedIDs.filter { kept[$0] != nil && !known.contains($0) }
        tasksByID = kept
        for record in persisted where !removed.contains(record.id) {
            if kept[record.id] == nil { tasksByID[record.id] = record }
            orderedIDs.append(record.id)
        }
        for record in kept.values { await persistCurrent(tasksByID[record.id] ?? record) }
        wireBackgroundTransferIfNeeded()
        ensureNetGuardObserverStarted()

        // Reconcile any background URLSession chunks that completed while the app was terminated
        // and reclaim only those the live queue can resume. Unverified tasks keep their pending work.
        _ = try? await backgroundTransfer.reconcilePendingChunks()
        _ = await backgroundTransfer.reclaimAllToForeground()

        // Resume large tasks that finished downloading in background and deferred merging to app open.
        let deferredReadyIDs = orderedIDs.reversed().filter { id in
            guard let record = tasksByID[id] else { return false }
            return record.status == .paused && record.note == Self.backgroundReadyToMergeNote
        }
        if !deferredReadyIDs.isEmpty {
            await resumeAfterBackgroundReconciliation(taskIDs: deferredReadyIDs, waitForCompletion: false)
        }
        await scheduleNextIfNeeded() // a task kept from a background wake may still wait for its turn

        broadcast(.snapshot(orderedTasks()))
    }

    public func pauseAll(reason: PauseReason) async {
        var pausedCount = 0
        var remainingBytes: Int64 = 0

        for id in orderedIDs {
            guard let record = tasksByID[id] else { continue }
            guard record.status == .queued || record.status == .running || record.status == .backgroundDownloading else { continue }
            if reason == .meteredNetwork && record.exemptFromNetworkGuard { continue }
            await pause(taskID: id, reason: reason)
            pausedCount += 1
            if let total = record.totalBytes, total > record.downloadedBytes {
                remainingBytes += (total - record.downloadedBytes)
            }
        }

        if reason == .meteredNetwork && pausedCount > 0 {
            if !(await netGuard.hasDeclinedCellularPrompt) {
                broadcast(.meteredGuardTriggered(pausedCount: pausedCount))
                await notifier.notifyMeteredPaused(pausedCount: pausedCount, remainingBytes: remainingBytes)
            }
        }
    }

    public func resumeHeldByNetwork() async {
        await notifier.cancelMeteredNotification()
        for id in orderedIDs.reversed() {
            guard let record = tasksByID[id],
                  record.status == .paused,
                  record.heldByNetwork else {
                continue
            }
            await transitionToQueuedForForeground(
                taskID: id, allowBackgroundDownloading: false, bypassMeteredGuard: false, scheduleImmediately: true)
        }
    }

    public func events() async -> AsyncStream<DownloadQueueEvent> {
        let id = UUID()
        let snapshot = orderedTasks()
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.yield(.snapshot(snapshot))
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    // MARK: - Scheduling & Concurrency Control

    private func concurrencyLimit() async -> Int {
        if let maxConcurrencyOverride {
            return maxConcurrencyOverride
        }
        let prefs = await preferencesStore.load()
        return min(max(prefs.maxConcurrentDownloads, 1), 3)
    }

    private func scheduleNextIfNeeded() async {
        let limit = await concurrencyLimit()
        while workerSlots.count < limit {
            // FIFO scheduling among queued tasks (orderedIDs is newest-first, so scan reversed).
            guard let nextID = orderedIDs.reversed().first(where: { id in
                tasksByID[id]?.status == .queued && workerSlots[id] == nil && stopSignals[id] == nil
                    && !hasStopRequest(id) && userStops[id] == nil
            }) else {
                break
            }

            let generation = UUID()
            workerSlots[nextID] = generation
            defer {
                if workerSlots[nextID] == generation, runningHandles[nextID] == nil {
                    workerSlots.removeValue(forKey: nextID)
                }
            }

            let blocked = await netGuard.isBlocked
            guard workerSlots[nextID] == generation, let record = tasksByID[nextID],
                  record.status == .queued, !hasStopRequest(nextID) else { continue }
            if blocked && !record.exemptFromNetworkGuard {
                await persistTransition(taskID: nextID, to: .paused, heldByNetwork: true)
                if !(await netGuard.hasDeclinedCellularPrompt) {
                    broadcast(.meteredGuardTriggered(pausedCount: 1))
                    let rem = max(0, (record.totalBytes ?? 0) - record.downloadedBytes)
                    await notifier.notifyMeteredPaused(pausedCount: 1, remainingBytes: rem)
                }
                continue
            }

            await persistTransition(taskID: nextID, to: .running)
            guard workerSlots[nextID] == generation, tasksByID[nextID]?.status == .running,
                  !hasStopRequest(nextID) else { continue }

            let approved = approvedPhotoRetries.remove(nextID) != nil
            let worker = Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                let suppressReschedule = await NativeMediaSaver.$approvedRetry.withValue(approved) {
                    await self.runTaskPipeline(taskID: nextID)
                }
                await self.finishWorkerSlot(taskID: nextID, generation: generation, suppressReschedule: suppressReschedule)
            }
            runningHandles[nextID] = worker
        }
    }

    // MARK: - Task Execution Pipeline (PLAN.md §7)

    private func runTaskPipeline(taskID: String) async -> Bool {
        guard let activeRecord = tasksByID[taskID] else { return false }
        let workDir = URL(fileURLWithPath: activeRecord.workDirectory, isDirectory: true)

        var failedDuringDownload = true
        var finalStatus: DownloadStatus = activeRecord.status
        var wasBackgroundHandoff = false

        do {
            try await prepareWorkDirectory(workDir)
            await backgroundTransfer.beginContinuedProcessing(taskID: taskID, title: activeRecord.title)

            if isStopping(taskID: taskID) {
                throw QueueControlError.interrupted
            }

            // Fast-path retry: if a verified merged/post-processed artifact already exists in `workDir`
            // (e.g. a previous `.saving` to Photos failed), skip download & merge and jump straight to `.saving`.
            let pending = pendingCheckpoints[taskID]
            if let readyArtifact = pending?.artifact ?? Self.loadVerifiedReadyArtifact(in: workDir) {
                guard readyArtifact.taskID == taskID,
                      !activeRecord.mediaKey.isEmpty, readyArtifact.mediaKey == activeRecord.mediaKey,
                      !activeRecord.sourceURL.isEmpty, readyArtifact.sourceURL == activeRecord.sourceURL,
                      readyArtifact.title == activeRecord.title else {
                    throw QueueControlError.expiredSelection
                }
                failedDuringDownload = false
                var readyURL = workDir.appendingPathComponent(readyArtifact.filename, isDirectory: false)
                var readyExtension = readyArtifact.fileExtension
                guard readyArtifact.exportPlan?.range == activeRecord.clipRange else {
                    throw QueueControlError.expiredSelection
                }
                if let plan = readyArtifact.exportPlan {
                    guard readyExtension == readyURL.pathExtension else { throw QueueControlError.expiredSelection }
                    try await verifyExport(readyURL, plan: plan)
                } else if readyArtifact.ordinaryVideo != true {
                    // Pre-contract remux checkpoints have only the persisted option label
                    // and tag. Keep the source until the recovered extraction is saved.
                    let label = activeRecord.optionLabel
                    if label.hasPrefix("仅音频") && label.localizedCaseInsensitiveContains("m4a") {
                        guard let export = postProcessor.exportLocal else { throw QueueControlError.expiredSelection }
                        let target = workDir.appendingPathComponent("recovered.m4a")
                        guard target != readyURL else { throw QueueControlError.expiredSelection }
                        let plan = try await export(readyURL, target, nil, true)
                        guard plan.audio, !plan.video, plan.range == nil else { throw QueueControlError.expiredSelection }
                        try await verifyExport(target, plan: plan)
                        readyURL = target
                        readyExtension = "m4a"
                    } else if label.hasPrefix("仅音频") || readyArtifact.tag == "音频" || activeRecord.savedTag == "音频" {
                        throw QueueControlError.expiredSelection
                    }
                }
                if let pending {
                    try commitCheckpoint(readyArtifact, inputs: pending.inputs, workDir: workDir)
                }
                let danmakuURL: URL? = readyArtifact.danmakuXMLPath.flatMap { saved in
                    let path = StoragePaths.relocated(saved, into: workDir)
                    return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
                }
                try await completeVideoPipeline(
                    taskID: taskID,
                    record: activeRecord,
                    workDir: workDir,
                    outputURL: readyURL,
                    title: readyArtifact.title,
                    tag: readyArtifact.tag,
                    usedIndex: readyArtifact.usedIndex,
                    fileExtension: readyExtension,
                    subs: readyArtifact.subs.map {
                        RawSubtitleItem(path: StoragePaths.relocated($0.path, into: workDir), lang: $0.lang, ext: $0.ext)
                    },
                    danmakuXML: danmakuURL,
                    burnedDanmaku: readyArtifact.burnedDanmaku,
                    notes: readyArtifact.notes
                )
                finalStatus = .done
                await progressStore.remove(taskID: taskID)
                pausingIDs.remove(taskID)
                cancellingIDs.remove(taskID)
                backgroundHandingOffIDs.remove(taskID)
                return false
            }

            if let gallery = try GallerySave.load(for: activeRecord, in: workDir) {
                failedDuringDownload = false
                try await completeGalleryPipeline(taskID: taskID, record: activeRecord, handle: nil,
                    files: gallery.files, livePairs: gallery.pairs, title: gallery.title,
                    tag: gallery.tag, usedIndex: gallery.index,
                    numbers: [], note: gallery.note, imageCount: gallery.count)
                await progressStore.remove(taskID: taskID)
                return false
            }

            let selection = liveHandles[taskID].flatMap { $0.key.isEmpty ? nil : $0 }
            // The app was closed while the system finished this download.
            let finished = selection == nil ? await finishedInBackground(activeRecord, workDir: workDir) : nil
            guard selection != nil || finished != nil else {
                throw QueueControlError.expiredSelection
            }

            let handle = selection?.key
            let needsBoth = finished.map { ($0.files?.count ?? 0) >= 2 } ?? ((selection?.option?.streamCount ?? 1) >= 2)
            let wantsAudio = finished.map { $0.audioOnly == true } ?? (selection?.option?.kind == .audio)
            let container = selection?.option?.container
                ?? PythonParseService.inferContainer(label: activeRecord.optionLabel, kind: .audio)
            let wantsM4A = wantsAudio && container.lowercased() == "m4a"

            // Reconcile only after establishing that this task can resume.
            if finished == nil {
                _ = try? await backgroundTransfer.reconcilePendingChunks(forTaskID: taskID)
            }
            if isStopping(taskID: taskID) { throw QueueControlError.interrupted }

            // 1. Download (or Clip extraction if clipRange + postProcessor.exportClip is configured).
            if let handle, let clipRange = activeRecord.clipRange,
               let clipHandler = postProcessor.exportClip {
                let clipProgress: @Sendable (Double) -> Void = { [progressStore, backgroundTransfer] fraction in
                    Task.detached(priority: .utility) {
                        await progressStore.update(TaskProgress(
                            taskID: LiveProgressStore.videoKey(for: taskID),
                            fractionCompleted: fraction,
                            downloadedBytes: 0,
                            totalBytes: nil,
                            speedBytesPerSecond: 0,
                            stageLabel: "裁剪片段"
                        ))
                        await backgroundTransfer.updateContinuedProgress(
                            taskID: taskID,
                            completedBytes: Int64(fraction * 1000),
                            totalBytes: 1000
                        )
                    }
                }
                if let clipResult = try await clipHandler(activeRecord, handle, clipRange, workDir, clipProgress) {
                    guard clipResult.title == activeRecord.title else { throw QueueControlError.expiredSelection }
                    if needsBoth || wantsM4A {
                        try await verifyExport(clipResult.outputURL, plan: .init(
                            range: clipRange, duration: clipRange.duration, video: needsBoth, audio: true))
                    }
                    failedDuringDownload = false
                    var clipXML: URL?
                    if activeRecord.flags.hasDanmakuSource == true {
                        let result = try? await prepareDanmaku(handle: handle, index: clipResult.optionIndex,
                            workDir: workDir, area: activeRecord.flags.danmakuAreaPercent, exportedRange: clipRange)
                        clipXML = result?.xml.map { URL(fileURLWithPath: $0) }
                    }
                    try await completeVideoPipeline(
                        taskID: taskID,
                        record: activeRecord,
                        workDir: workDir,
                        outputURL: clipResult.outputURL,
                        title: clipResult.title,
                        tag: clipResult.tag,
                        usedIndex: clipResult.optionIndex,
                        fileExtension: clipResult.fileExtension,
                        subs: [],
                        danmakuXML: clipXML,
                        burnedDanmaku: false,
                        notes: clipResult.note.isEmpty ? [] : [clipResult.note]
                    )
                    finalStatus = .done
                    return false
                }
            }

            let response: RawDownloadResult
            if let finished {
                response = finished
            } else {
                response = try await invokeDownload(
                    taskID: taskID, record: activeRecord, handle: handle ?? "", workDir: workDir)
            }
            if let errorText = response.error, !errorText.isEmpty {
                if response.cancelled == true || isStopping(taskID: taskID) {
                    throw QueueControlError.interrupted
                }
                if errorText == "所选格式已失效，请重新解析" { throw QueueControlError.expiredSelection }
                throw QueueControlError.downloadFailed(errorText)
            }

            if isStopping(taskID: taskID) {
                throw QueueControlError.interrupted
            }

            if response.video_key != nil || !activeRecord.mediaKey.isEmpty,
               response.video_key != activeRecord.mediaKey || response.title != activeRecord.title {
                throw QueueControlError.expiredSelection
            }

            // Download stage succeeded; failures from here on are post-processing/saving failures.
            failedDuringDownload = false

            let files = (response.files ?? []).map { URL(fileURLWithPath: $0) }
            let resolvedTitle = (response.title?.isEmpty == false) ? response.title! : activeRecord.title
            let resolvedTag = (response.tag?.isEmpty == false) ? response.tag! : (activeRecord.savedTag ?? activeRecord.optionLabel)
            let usedIndex = response.index ?? activeRecord.optionIndex

            // 2. Gallery + Live Photos branch.
            if response.gallery == true {
                guard activeRecord.clipRange == nil, !wantsAudio, response.extractAudio != true else {
                    throw QueueControlError.expiredSelection
                }
                try await completeGalleryPipeline(
                    taskID: taskID,
                    record: activeRecord,
                    handle: handle,
                    files: files,
                    livePairs: (response.live_pairs ?? []).map {
                        LivePhotoPairPath(photoURL: URL(fileURLWithPath: $0.photo), videoURL: URL(fileURLWithPath: $0.video))
                    },
                    title: resolvedTitle,
                    tag: resolvedTag,
                    usedIndex: usedIndex,
                    numbers: (response.numbers ?? []) + (response.live_pairs ?? []).compactMap(\.number),
                    note: response.note,
                    imageCount: response.images ?? response.count ?? max(files.count, response.live_pairs?.count ?? 0)
                )
                finalStatus = .done
                await progressStore.remove(taskID: taskID)
                pausingIDs.remove(taskID)
                cancellingIDs.remove(taskID)
                backgroundHandingOffIDs.remove(taskID)
                return false
            }

            guard !files.isEmpty else {
                throw QueueControlError.downloadFailed("下载结果缺少媒体文件")
            }

            var outputURL = files[0]
            var ext = (response.ext?.isEmpty == false) ? response.ext! : (outputURL.pathExtension.isEmpty ? "mp4" : outputURL.pathExtension)
            var notes: [String] = []
            if let fallback = response.fallback, !fallback.isEmpty {
                notes.append("\(fallback) 下载失败，已自动改为 \(resolvedTag)")
            }
            if let responseNote = response.note, !responseNote.isEmpty {
                notes.append(responseNote)
            }

            var consumedSourceFiles: [URL] = []
            var intermediateMergedURL: URL?

            let downloadedFileBytes = files.reduce(Int64(0)) { $0 + Self.fileSize(at: $1) }
            let progressSnapshot = await progressStore.snapshot()
            let progressEntry = progressSnapshot[LiveProgressStore.videoKey(for: taskID)] ?? progressSnapshot[taskID]
            let existingDownloaded = max(tasksByID[taskID]?.downloadedBytes ?? 0, progressEntry?.downloadedBytes ?? 0)
            let resolvedDownloadedBytes = max(downloadedFileBytes, existingDownloaded)
            let resolvedTotalBytes: Int64? = {
                if let existingTotal = tasksByID[taskID]?.totalBytes ?? progressEntry?.totalBytes, existingTotal > 0 {
                    return max(existingTotal, resolvedDownloadedBytes)
                }
                return resolvedDownloadedBytes > 0 ? resolvedDownloadedBytes : nil
            }()

            // 3. Merge dual streams (video + audio) via MediaPostProcessor.merge.
            if files.count >= 2 {
                requestNotificationAuthorizationIfNeeded()
                await persistTransition(
                    taskID: taskID,
                    to: .merging,
                    downloadedBytes: resolvedDownloadedBytes > 0 ? resolvedDownloadedBytes : nil,
                    totalBytes: resolvedTotalBytes
                )
                let isPhotoMovie = response.photoMovie == true
                let mergeStage = isPhotoMovie ? "合成配乐视频" : "合并音视频"
                updateStageProgress(taskID: taskID, fraction: 0, stage: mergeStage)
                let mergedURL = workDir.appendingPathComponent("merged.mp4", isDirectory: false)
                Self.removeFileIfExists(mergedURL)
                Self.removeFileIfExists(Self.readyArtifactManifestURL(in: workDir))

                let requiredBytes = Self.requiredMergeBytes(
                    videoSize: Self.fileSize(at: files[0]),
                    audioSize: Self.fileSize(at: files[1])
                )
                if requiredBytes > 0,
                   let availableBytes = availableDiskSpace(workDir),
                   availableBytes < requiredBytes {
                    throw QueueControlError.insufficientDiskSpace(
                        requiredBytes: requiredBytes,
                        availableBytes: availableBytes
                    )
                }

                let mergeProgressThrottle = PostProcessProgressThrottle(
                    minIntervalSeconds: Self.postProcessProgressMinIntervalSeconds
                )
                let report: @Sendable (Double) -> Void = { [weak self] fraction in
                    guard mergeProgressThrottle.shouldEmit(fraction: fraction), let self else { return }
                    Task.detached(priority: .utility) {
                        await self.reportPostProcessProgress(taskID: taskID, fraction: fraction, stage: mergeStage)
                    }
                }
                let silentURL = workDir.appendingPathComponent("photo-movie.mp4", isDirectory: false)
                defer { if isPhotoMovie { Self.removeFileIfExists(silentURL) } }
                do {
                    var video = files[0]
                    if isPhotoMovie {
                        guard files.count == 2, let make = postProcessor.photoMovie else {
                            throw QueueControlError.downloadFailed("没有拿到完整的照片和配乐，请重新解析")
                        }
                        waitsForForeground.insert(taskID)
                        defer { waitsForForeground.remove(taskID) }
                        video = try await make(files[0], files[1], silentURL, report)
                        if isStopping(taskID: taskID) { throw QueueControlError.interrupted }
                    }
                    outputURL = try await postProcessor.merge(video, files[1], mergedURL) { fraction in
                        if !isPhotoMovie { report(fraction) }
                    }
                } catch {
                    Self.removeFileIfExists(mergedURL)
                    Self.removeFileIfExists(Self.readyArtifactManifestURL(in: workDir))
                    throw error
                }
                guard Self.fileSize(at: outputURL) > 0 else {
                    Self.removeFileIfExists(outputURL)
                    throw QueueControlError.downloadFailed("合并后的视频文件为空")
                }
                ext = "mp4"
                if isStopping(taskID: taskID) {
                    if outputURL.standardizedFileURL != files[0].standardizedFileURL,
                       outputURL.standardizedFileURL != files[1].standardizedFileURL {
                        Self.removeFileIfExists(outputURL)
                    }
                    throw QueueControlError.interrupted
                }
                consumedSourceFiles = [files[0], files[1]]
                intermediateMergedURL = outputURL
            } else if postProcessor.isMPEGTS(outputURL) {
                // 4. HLS MPEG-TS -> MP4 remux.
                await persistTransition(
                    taskID: taskID,
                    to: .converting,
                    downloadedBytes: resolvedDownloadedBytes > 0 ? resolvedDownloadedBytes : nil,
                    totalBytes: resolvedTotalBytes
                )
                updateStageProgress(taskID: taskID, fraction: 0, stage: "转封装 MP4")
                let remuxURL = workDir.appendingPathComponent("remux.mp4", isDirectory: false)
                Self.removeFileIfExists(remuxURL)
                do {
                    outputURL = try await postProcessor.remuxTS(outputURL, remuxURL)
                    ext = "mp4"
                    if Self.fileSize(at: outputURL) > 0,
                       outputURL.standardizedFileURL != files[0].standardizedFileURL {
                        consumedSourceFiles = [files[0]]
                    }
                } catch is CancellationError {
                    Self.removeFileIfExists(remuxURL)
                    throw QueueControlError.interrupted
                } catch {
                    Self.removeFileIfExists(remuxURL)
                    ext = "ts"
                }
                if isStopping(taskID: taskID) { throw QueueControlError.interrupted }
            }

            // Preserve the original selection even if fallback returns fewer streams.
            let audioOnly = wantsAudio || response.extractAudio == true || response.audioOnly == true
            let directM4A = audioOnly && (response.ext?.lowercased() == "m4a" || files[0].pathExtension.lowercased() == "m4a")
            var exportPlan: MediaPostProcessor.ExportPlan?
            if activeRecord.clipRange != nil || response.extractAudio == true || wantsM4A || directM4A {
                guard let export = postProcessor.exportLocal, files.count <= 2 else {
                    throw QueueControlError.downloadFailed("无法导出所选片段或音频")
                }
                await persistTransition(taskID: taskID, to: .converting)
                let requireAudio = audioOnly || needsBoth || files.count == 2
                guard !needsBoth || !audioOnly else { throw QueueControlError.expiredSelection }
                ext = audioOnly ? "m4a" : "mp4"
                let target = workDir.appendingPathComponent("selection.\(ext)")
                guard !files.contains(target), target != outputURL else { throw QueueControlError.expiredSelection }
                let plan = try await export(outputURL, target, activeRecord.clipRange, requireAudio)
                guard plan.video == !audioOnly, plan.range == activeRecord.clipRange,
                      !requireAudio || plan.audio else {
                    throw QueueControlError.downloadFailed("导出轨道不符合要求")
                }
                exportPlan = plan
                consumedSourceFiles = Array(Set(files + [outputURL]))
                outputURL = target
                if isStopping(taskID: taskID) { throw QueueControlError.interrupted }
            }

            // 5. GIF conversion (X animated GIF).
            // 0 means the original size, without a limit.
            if exportPlan == nil, let gifMaxBytes = response.gif {
                await persistTransition(taskID: taskID, to: .converting)
                updateStageProgress(taskID: taskID, fraction: 0, stage: "转成 GIF")
                let gifURL = workDir.appendingPathComponent("out.gif", isDirectory: false)
                do {
                    let gifResult = try await postProcessor.makeGIF(outputURL, gifURL, gifMaxBytes) { [weak self] fraction in
                        guard let self else { return }
                        Task.detached(priority: .utility) {
                            await self.reportPostProcessProgress(taskID: taskID, fraction: fraction, stage: "转成 GIF")
                        }
                    }
                    outputURL = gifResult.url
                    ext = "gif"
                    if !gifResult.note.isEmpty {
                        notes.append(gifResult.note)
                    }
                } catch is CancellationError {
                    throw QueueControlError.interrupted
                } catch {
                    try? FileManager.default.removeItem(at: gifURL)
                    notes.append("转成 GIF 失败，已存成 MP4 视频（\(error.localizedDescription)）")
                }
                if isStopping(taskID: taskID) { throw QueueControlError.interrupted }
            }

            // 6. Optional danmaku burning (if enabled and composer wired).
            var danmakuXML: URL?
            var burnedDanmaku = false
            if let handle, exportPlan?.video != false, activeRecord.flags.danmaku, let burnHandler = postProcessor.burnDanmaku {
                await persistTransition(taskID: taskID, to: .burning)
                updateStageProgress(taskID: taskID, fraction: 0, stage: "生成弹幕版")
                do {
                    let dmResult = try await prepareDanmaku(handle: handle, index: usedIndex,
                        workDir: workDir, area: activeRecord.flags.danmakuAreaPercent, exportedRange: exportPlan?.range)
                    if let xml = dmResult.xml { danmakuXML = URL(fileURLWithPath: xml) }
                    if let layoutPath = dmResult.layout, danmakuXML != nil {
                        let burnedOut = workDir.appendingPathComponent("danmaku.mp4", isDirectory: false)
                        let burned = try await burnHandler(
                            outputURL,
                            URL(fileURLWithPath: layoutPath),
                            burnedOut,
                            activeRecord.flags.danmakuFPS,
                            activeRecord.flags.danmakuAreaPercent
                        ) { [weak self] fraction in
                            guard let self else { return }
                            Task.detached(priority: .utility) {
                                await self.reportPostProcessProgress(taskID: taskID, fraction: fraction, stage: "生成弹幕版")
                            }
                        }
                        outputURL = burned.url
                        ext = "mp4"
                        burnedDanmaku = true
                        if !burned.note.isEmpty {
                            notes.append(burned.note)
                        }
                    }
                } catch is CancellationError {
                    throw QueueControlError.interrupted
                } catch {
                    notes.append("弹幕版生成失败，已保存原视频（\(error.localizedDescription)）")
                }
                if isStopping(taskID: taskID) { throw QueueControlError.interrupted }
            } else if let handle, activeRecord.flags.hasDanmakuSource == true, ext.lowercased() != "gif" {
                // The clip fast path already returned. Whole-video fallbacks use the original clock.
                let result = try? await prepareDanmaku(handle: handle, index: usedIndex,
                    workDir: workDir, area: activeRecord.flags.danmakuAreaPercent, exportedRange: exportPlan?.range)
                danmakuXML = result?.xml.map { URL(fileURLWithPath: $0) }
                if isStopping(taskID: taskID) { throw QueueControlError.interrupted }
            }

            if let exportPlan { try await verifyExport(outputURL, plan: exportPlan) }

            // Persist ready-to-save manifest and drop consumed source streams BEFORE `saveVideo`
            // so peak disk drops from 3x (sources + merged + Photos copy) to 2x (merged + Photos copy).
            // If saving fails (e.g. `.photos` permission/storage error), `merged.mp4` + manifest remain for instant retry.
            if !consumedSourceFiles.isEmpty || activeRecord.clipRange == nil {
                let finalSize = Self.fileSize(at: outputURL)
                if finalSize > 0,
                   outputURL.deletingLastPathComponent().standardizedFileURL == workDir.standardizedFileURL {
                    let readyArtifact = ReadyMergedArtifact(
                        ordinaryVideo: exportPlan == nil,
                        exportPlan: exportPlan,
                        taskID: taskID,
                        mediaKey: activeRecord.mediaKey,
                        sourceURL: activeRecord.sourceURL,
                        filename: outputURL.lastPathComponent,
                        fileSizeBytes: finalSize,
                        title: resolvedTitle,
                        tag: resolvedTag,
                        usedIndex: usedIndex,
                        fileExtension: ext,
                        subs: response.subs ?? [],
                        danmakuXMLPath: danmakuXML?.path,
                        burnedDanmaku: burnedDanmaku,
                        notes: notes
                    )
                    var candidates = consumedSourceFiles
                    if let intermediateMergedURL {
                        candidates.append(intermediateMergedURL)
                    }
                    try commitCheckpoint(readyArtifact, inputs: candidates, workDir: workDir)
                }
            }

            // 7. Save -> Finishing (non-cancellable!) -> History -> Done.
            try await completeVideoPipeline(
                taskID: taskID,
                record: activeRecord,
                workDir: workDir,
                outputURL: outputURL,
                title: resolvedTitle,
                tag: resolvedTag,
                usedIndex: usedIndex,
                fileExtension: ext,
                subs: response.subs ?? [],
                danmakuXML: danmakuXML,
                burnedDanmaku: burnedDanmaku,
                notes: notes
            )
            finalStatus = .done
        } catch QueueControlError.interrupted {
            (finalStatus, wasBackgroundHandoff) = await handlePipelineInterruption(taskID: taskID)
        } catch PythonBridgeError.cancelled {
            (finalStatus, wasBackgroundHandoff) = await handlePipelineInterruption(taskID: taskID)
        } catch is CancellationError {
            (finalStatus, wasBackgroundHandoff) = await handlePipelineInterruption(taskID: taskID)
        } catch {
            if isStopping(taskID: taskID) {
                (finalStatus, wasBackgroundHandoff) = await handlePipelineInterruption(taskID: taskID)
            } else {
                finalStatus = .failed
                let failure: Error = Self.isMissingParsedInfoError(error) ? QueueControlError.expiredSelection : error
                let message: String
                if case QueueControlError.expiredSelection = failure,
                   NativeMediaSaver.hasPendingPhotoCommit(paths: paths, taskID: taskID) {
                    message = MediaSaverError.photoCommitUncertain.localizedDescription
                } else {
                    message = failure.localizedDescription
                }
                await persistTransition(taskID: taskID, to: .failed, errorMessage: message)
                await backgroundTransfer.endContinuedProcessing(taskID: taskID, success: false)
                await notifier.notifyDownloadFailed(taskID: taskID, title: activeRecord.title, error: message)
            }
        }

        if cancellingIDs.contains(taskID), finalStatus == .paused || finalStatus == .backgroundDownloading {
            finalStatus = .cancelled
            wasBackgroundHandoff = false
            await persistTransition(taskID: taskID, to: .cancelled, heldByNetwork: false, errorMessage: "已取消")
        }

        // Cleanup work directory strictly according to `DownloadStateMachine.preservesWorkDirectory`.
        if !DownloadStateMachine.preservesWorkDirectory(on: finalStatus, failedDuringDownload: failedDuringDownload) {
            await cleanupWorkArtifacts(for: activeRecord)
        }
        if !wasBackgroundHandoff {
            await progressStore.remove(taskID: taskID)
        }
        pausingIDs.remove(taskID)
        cancellingIDs.remove(taskID)
        backgroundHandingOffIDs.remove(taskID)
        return wasBackgroundHandoff
    }

    private func prepareDanmaku(handle: String, index: Int, workDir: URL, area: Int,
                                exportedRange: TimeRangeSeconds?) async throws -> RawDanmakuPrepare {
        let args = try BridgeJSONCodec.encodeObject([
            "key": handle, "index": index, "out_dir": workDir.appendingPathComponent("dm").path,
            "start": exportedRange?.start ?? 0, "end": exportedRange?.end ?? 0, "area": area
        ])
        let raw = try await pythonRuntime.call(function: PythonBridgeFunction.danmakuPrepare, argsJSON: args)
        let result = try BridgeJSONCodec.decodePayload(RawDanmakuPrepare.self, from: raw)
        if let error = result.error, !error.isEmpty { throw QueueControlError.downloadFailed(error) }
        return result
    }

    private func verifyExport(_ url: URL, plan: MediaPostProcessor.ExportPlan) async throws {
        guard let verify = postProcessor.verifyExport,
              url.pathExtension.lowercased() == (plan.video ? "mp4" : "m4a"),
              plan.range == nil || plan.duration == plan.range?.duration else {
            throw QueueControlError.downloadFailed("无法验证导出文件")
        }
        try await verify(url, plan)
    }

    private func completeVideoPipeline(
        taskID: String,
        record: DownloadTaskRecord,
        workDir: URL,
        outputURL: URL,
        title: String,
        tag: String,
        usedIndex: Int,
        fileExtension: String,
        subs: [RawSubtitleItem],
        danmakuXML: URL?,
        burnedDanmaku: Bool,
        notes: [String]
    ) async throws {
        if isStopping(taskID: taskID) { throw QueueControlError.interrupted }

        await persistTransition(taskID: taskID, to: .saving)
        updateStageProgress(taskID: taskID, fraction: 1.0, stage: "正在保存")

        // Byte cap leaves room for the " [tag] [弹幕版].ext" suffix inside NativeMediaSaver.maxFilenameBytes,
        // so a long CJK / emoji title is shortened instead of losing the quality tag.
        let safeTitle = NativeMediaSaver.truncated(mediaSaver.safeFilename(title, maxLength: 80), maxUTF8Bytes: 150)
        let baseName = burnedDanmaku ? "\(safeTitle) [\(tag)] [弹幕版]" : "\(safeTitle) [\(tag)]"
        let suggestedFilename = "\(baseName).\(fileExtension)"

        let prefs = await preferencesStore.load()
        let saved = try await NativeMediaSaver.$saveTaskID.withValue(taskID) {
            try await mediaSaver.saveVideo(
                fileURL: outputURL,
                suggestedFilename: suggestedFilename,
                destination: prefs.saveDestination
            )
        }

        // POINT OF NO RETURN: `.finishing` cannot be cancelled or paused.
        await persistTransition(
            taskID: taskID,
            to: .finishing,
            savedTag: tag,
            downloadedBytes: saved.fileSizeBytes,
            totalBytes: saved.fileSizeBytes,
            savedURI: saved.primaryURI,
            savedWhere: saved.locationDescription,
            note: notes.isEmpty ? nil : notes.joined(separator: "；")
        )
        pausingIDs.remove(taskID)
        cancellingIDs.remove(taskID)
        updateStageProgress(taskID: taskID, fraction: 1.0, stage: "收尾处理")

        // Save extra files (subtitles, danmaku XML, cover) best-effort without failing the saved video.
        // Save retries only reuse the manifest XML. A permanent video key cannot replace a live handle.
        if let danmakuXML, let xml = try? await mediaSaver.saveExtra(
            fileURL: danmakuXML, category: .danmaku, filename: "\(baseName).xml"
        ), !burnedDanmaku {
            let lookup = DanmakuFileLookup(paths: paths, saver: mediaSaver)
            await Task.detached(priority: .utility) {
                try? lookup.associate(xml: xml, with: saved.primaryURI)
                if let copy = saved.secondaryFileURL { try? lookup.associate(xml: xml, with: copy.absoluteString) }
            }.value
        }

        var savedSubCount = 0
        for sub in subs {
            let subURL = URL(fileURLWithPath: sub.path)
            let subExt = (sub.ext?.isEmpty == false) ? sub.ext! : "srt"
            let subFilename = "\(baseName).\(sub.lang).\(subExt)"
            if (try? await mediaSaver.saveExtra(fileURL: subURL, category: .subtitles, filename: subFilename)) != nil {
                savedSubCount += 1
            }
        }

        var coverSaved = false
        if record.flags.cover, let handle = liveHandles[taskID]?.key {
            let coverDir = workDir.appendingPathComponent("cover", isDirectory: true)
            if let coverArgs = try? BridgeJSONCodec.encodeObject(["key": handle, "out_dir": coverDir.path]),
               let coverRaw = try? await pythonRuntime.call(function: PythonBridgeFunction.cover, argsJSON: coverArgs),
               let coverResp = try? BridgeJSONCodec.decodePayload(RawCoverResult.self, from: coverRaw),
               let coverPath = coverResp.path {
                let coverExt = (coverResp.ext?.isEmpty == false) ? coverResp.ext! : "jpg"
                let coverName = "\(safeTitle) [封面].\(coverExt)"
                if (try? await mediaSaver.saveExtra(
                    fileURL: URL(fileURLWithPath: coverPath),
                    category: .covers,
                    filename: coverName
                )) != nil {
                    coverSaved = true
                }
            }
            // Description sidecar (title, uploader, URL, date, text) next to the cover; best-effort.
            let descDir = workDir.appendingPathComponent("description", isDirectory: true)
            if let descArgs = try? BridgeJSONCodec.encodeObject(["key": handle, "out_dir": descDir.path]),
               let descRaw = try? await pythonRuntime.call(function: PythonBridgeFunction.description, argsJSON: descArgs),
               let descResp = try? BridgeJSONCodec.decodePayload(RawCoverResult.self, from: descRaw),
               let descPath = descResp.path {
                _ = try? await mediaSaver.saveExtra(
                    fileURL: URL(fileURLWithPath: descPath),
                    category: .covers,
                    filename: "\(safeTitle) [简介].txt"
                )
            }
        }

        let qualitySuffix = burnedDanmaku ? " 弹幕版" : ""
        if let handle = liveHandles[taskID]?.key {
            try? await library.recordDownload(
                mediaKey: handle,
                optionIndex: usedIndex,
                savedURI: saved.primaryURI,
                sizeBytes: saved.fileSizeBytes,
                qualitySuffix: qualitySuffix,
                outputs: saved.outputs
            )
        }

        await cleanupWorkArtifacts(for: record)
        await backgroundTransfer.endContinuedProcessing(taskID: taskID, success: true)
        await notifier.notifyDownloadCompleted(
            taskID: taskID,
            title: record.title,
            tag: tag,
            savedWhere: saved.locationDescription
        )

        await persistTransition(
            taskID: taskID,
            to: .done,
            savedTag: tag,
            downloadedBytes: saved.fileSizeBytes,
            totalBytes: saved.fileSizeBytes,
            savedURI: saved.primaryURI,
            savedWhere: saved.locationDescription,
            note: notes.isEmpty ? nil : notes.joined(separator: "；")
        )

        if let doneRecord = tasksByID[taskID] {
            var extras: [String] = []
            if burnedDanmaku { extras.append("弹幕版") }
            if savedSubCount > 0 { extras.append("\(savedSubCount) 个字幕") }
            if coverSaved { extras.append("封面") }
            let extraSuffix = extras.isEmpty ? "" : "（\(extras.joined(separator: "、"))）"
            let toast = "✓ 已保存到\(saved.locationDescription)\(extraSuffix)"
            broadcast(.taskCompleted(doneRecord, toastMessage: toast))
        }
    }

    private func completeGalleryPipeline(
        taskID: String,
        record: DownloadTaskRecord,
        handle: String?,
        files: [URL],
        livePairs: [LivePhotoPairPath],
        title: String,
        tag: String,
        usedIndex: Int,
        numbers: [Int],
        note: String?,
        imageCount: Int
    ) async throws {
        if isStopping(taskID: taskID) { throw QueueControlError.interrupted }

        await persistTransition(taskID: taskID, to: .saving)
        updateStageProgress(taskID: taskID, fraction: 1.0, stage: "正在保存")

        let workDir = URL(fileURLWithPath: record.workDirectory, isDirectory: true)

        let gallery = GallerySave(taskID: taskID, mediaKey: record.mediaKey, source: record.sourceURL,
                                  title: title, tag: tag, index: usedIndex, count: imageCount,
                                  files: files, pairs: livePairs, note: note)
        try JSONEncoder().encode(gallery).write(to: workDir.appendingPathComponent(".gallery-save.json"), options: .atomic)

        let safeTitle = mediaSaver.safeFilename(title, maxLength: 40)
        let saved = try await NativeMediaSaver.$saveTaskID.withValue(taskID) {
            try await mediaSaver.saveGallery(
                files: files,
                livePhotoPairs: livePairs,
                albumTitle: imageCount > 1 ? safeTitle : nil
            )
        }

        // POINT OF NO RETURN: `.finishing` cannot be cancelled.
        await persistTransition(
            taskID: taskID,
            to: .finishing,
            savedTag: tag,
            downloadedBytes: saved.fileSizeBytes,
            totalBytes: saved.fileSizeBytes,
            savedURI: saved.primaryURI,
            savedWhere: saved.locationDescription,
            note: note?.isEmpty == false ? note : nil
        )
        pausingIDs.remove(taskID)
        cancellingIDs.remove(taskID)

        if let handle {
            try? await library.recordDownload(mediaKey: handle, optionIndex: usedIndex,
                                              savedURI: saved.primaryURI, sizeBytes: saved.fileSizeBytes, qualitySuffix: "",
                                              outputs: saved.outputs.map { Self.numbered($0, numbers) })
        }

        await cleanupWorkArtifacts(for: record)
        await backgroundTransfer.endContinuedProcessing(taskID: taskID, success: true)
        await notifier.notifyDownloadCompleted(
            taskID: taskID,
            title: record.title,
            tag: tag,
            savedWhere: saved.locationDescription
        )

        await persistTransition(
            taskID: taskID,
            to: .done,
            savedTag: tag,
            downloadedBytes: saved.fileSizeBytes,
            totalBytes: saved.fileSizeBytes,
            savedURI: saved.primaryURI,
            savedWhere: saved.locationDescription,
            note: note?.isEmpty == false ? note : nil
        )

        if let doneRecord = tasksByID[taskID] {
            let toast = "✓ 已保存 \(Self.gallerySummary(files: files, livePhotos: livePairs.count))到\(saved.locationDescription)"
            broadcast(.taskCompleted(doneRecord, toastMessage: toast))
        }
    }

    /// Each output's place in the post, which the history's label depends on.
    static func numbered(_ outputs: [SavedOutput], _ numbers: [Int]) -> [SavedOutput] {
        guard outputs.count == numbers.count else { return outputs }
        return zip(outputs, numbers).map { SavedOutput(uri: $0.uri, role: $0.role, format: $0.format, number: $1) }
    }

    static func gallerySummary(files: [URL], livePhotos: Int) -> String {
        let clips = files.filter { ["mp4", "mov", "webm"].contains($0.pathExtension.lowercased()) }.count
        let parts = [(files.count - clips, "张图片"), (livePhotos, "张实况照片"), (clips, "段实况视频")]
        return parts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: "、")
    }

    private static func isMissingParsedInfoError(_ error: Error) -> Bool {
        guard case let PythonBridgeError.remoteError(code, _) = error else {
            return false
        }
        let normalized = code.lowercased()
        return normalized == "key_error" || normalized == "keyerror" || normalized == "indexerror"
    }

    /// The result of a download that finished in the background, rebuilt from its handoff plan.
    /// Nil unless every byte was reconciled and the plan and files match the task; the files then stay as they are.
    private func finishedInBackground(_ record: DownloadTaskRecord, workDir: URL) async -> RawDownloadResult? {
        guard let chunks = try? await store.fetchChunks(taskID: record.id, states: nil),
              LiveBackgroundTransfer.isReconciled(taskID: record.id, chunks: chunks, paths: paths),
              let plan = BackgroundHandoffPlanStore.load(taskID: record.id, paths: paths)?.finish,
              let files = plan.verifiedFiles(for: record, in: workDir) else { return nil }
        // These need the parsed page, which is gone.
        var missing = ["下载记录"]
        if record.flags.subtitles, !plan.audioOnly { missing.append("字幕") }
        if record.flags.hasDanmakuSource == true { missing.append("弹幕") }
        if record.flags.cover { missing.append("封面和简介") }
        let note = "App 关闭后在后台下完，没有保存\(missing.joined(separator: "、"))"
        return RawDownloadResult(
            extractAudio: plan.extractAudio, audioOnly: plan.audioOnly, video_key: plan.videoKey,
            files: files.map(\.path), subs: nil, title: plan.title, tag: plan.tag, index: plan.index, fallback: nil,
            ext: files.count == 1 ? files[0].pathExtension : "mp4", note: note, gallery: nil, count: nil, images: nil, numbers: nil,
            gif: plan.gifMaxBytes, photoMovie: nil, live_pairs: nil, error: nil, cancelled: nil
        )
    }

    private func invokeDownload(
        taskID: String,
        record: DownloadTaskRecord,
        handle: String,
        workDir: URL
    ) async throws -> RawDownloadResult {
        let pickString = (record.pickedImageIndices ?? []).map(String.init).joined(separator: ",")
        let downloadArgs: [String: Any] = [
            "task_id": taskID,
            "key": handle,
            "video_key": record.mediaKey,
            "source_url": record.sourceURL,
            "title": record.title,
            "index": record.optionIndex,
            "out_dir": workDir.path,
            "want_subs": record.flags.subtitles,
            "pick": pickString
        ]
        let argsJSON = try BridgeJSONCodec.encodeObject(downloadArgs)
        let rawResponse = try await pythonRuntime.call(function: PythonBridgeFunction.download, argsJSON: argsJSON)
        return try BridgeJSONCodec.decodePayload(RawDownloadResult.self, from: rawResponse)
    }

    // MARK: - Helpers

    private func finishWorkerSlot(taskID: String, generation: UUID, suppressReschedule: Bool) async {
        guard workerSlots[taskID] == generation else { return }
        workerSlots.removeValue(forKey: taskID)
        runningHandles.removeValue(forKey: taskID)
        lastContinuedProgressReportAt.removeValue(forKey: taskID)
        if !suppressReschedule {
            await scheduleNextIfNeeded()
        }
    }

    internal static func shouldRequestNotificationAuthorizationOnEnqueue(
        media: ParsedMedia,
        option: MediaOption?,
        flags: DownloadFlags,
        clipRange: TimeRangeSeconds?
    ) -> Bool {
        if flags.danmaku { return true }
        if let option, option.streamCount >= 2 { return true }
        if let clipRange {
            return clipRange.duration >= longDownloadNotificationDurationThreshold
        }
        if let sizeBytes = option?.sizeBytes, sizeBytes >= longDownloadNotificationByteThreshold {
            return true
        }
        if let duration = media.durationSeconds, duration >= longDownloadNotificationDurationThreshold {
            return true
        }
        return false
    }

    private func requestNotificationAuthorizationIfNeeded() {
        guard !didRequestNotificationAuthorization else { return }
        didRequestNotificationAuthorization = true
        Task.detached(priority: .utility) { [notifier] in
            await notifier.requestAuthorizationIfNeeded()
        }
    }

    private func wireBackgroundTransferIfNeeded() {
        guard !didWireBackgroundTransfer,
              let liveTransfer = backgroundTransfer as? LiveBackgroundTransfer else {
            return
        }
        didWireBackgroundTransfer = true
        liveTransfer.setTier3PauseHandler { [weak self] taskID in
            await self?.pauseAndWait(taskID: taskID)
        }
        liveTransfer.setRefusalHandler { [weak self] in await self?.settleRefusedHandoff($0) }
        liveTransfer.setHandoffCheck { [weak self] in await self?.isHandoffWanted($0) ?? false }
        liveTransfer.setHandoffDroppedHandler { [weak self] in await self?.takeBackDroppedHandoff($0) }
        liveTransfer.setFollowedDownloadEndHandler { [weak self] in await self?.finishFollowedDownload($0) }
        liveTransfer.setHandoffSelectionProvider { [weak self] id in
            await self?.handoffSelection(id)
        }
        liveTransfer.setHandoffSuspendHandler { [weak self] taskID in
            await self?.suspendForBackgroundHandoff(taskID: taskID) ?? true
        }
        liveTransfer.setReconciliationCompletionHandler { [weak self] taskIDs, waitForCompletion in
            await self?.resumeAfterBackgroundReconciliation(taskIDs: taskIDs, waitForCompletion: waitForCompletion)
        }
    }

    private func isStopping(taskID: String) -> Bool {
        Task.isCancelled || hasStopRequest(taskID)
    }

    private func hasStopRequest(_ taskID: String) -> Bool {
        pausingIDs.contains(taskID)
            || cancellingIDs.contains(taskID)
            || backgroundHandingOffIDs.contains(taskID)
    }

    private func handlePipelineInterruption(taskID: String) async -> (finalStatus: DownloadStatus, wasBackgroundHandoff: Bool) {
        let finalStatus: DownloadStatus
        let wasBackgroundHandoff: Bool
        if backgroundHandingOffIDs.contains(taskID) {
            wasBackgroundHandoff = true
            finalStatus = .backgroundDownloading
            await persistTransition(taskID: taskID, to: .backgroundDownloading)
        } else if !cancellingIDs.contains(taskID) {
            // Also when nobody asked for a stop: only a cancel may delete files.
            wasBackgroundHandoff = false
            finalStatus = .paused
            await persistTransition(taskID: taskID, to: .paused)
        } else {
            wasBackgroundHandoff = false
            finalStatus = .cancelled
            await persistTransition(taskID: taskID, to: .cancelled, heldByNetwork: false, errorMessage: "已取消")
        }
        await backgroundTransfer.endContinuedProcessing(taskID: taskID, success: false)
        return (finalStatus, wasBackgroundHandoff)
    }

    @discardableResult
    private func transitionToQueuedForForeground(
        taskID: String,
        allowBackgroundDownloading: Bool,
        allowPaused: Bool = true,
        byUser: Bool = false,
        bypassMeteredGuard: Bool,
        scheduleImmediately: Bool
    ) async -> Bool {
        func isEligible(_ status: DownloadStatus) -> Bool {
            (allowPaused && status == .paused) || (allowBackgroundDownloading && status == .backgroundDownloading)
        }

        guard let current = tasksByID[taskID],
              isEligible(current.status),
              DownloadStateMachine.canTransition(from: current.status, to: .queued) else {
            return false
        }
        guard !cancellingIDs.contains(taskID) else { return false }
        if byUser {
            userStops.removeValue(forKey: taskID)
            tasksByID[taskID] = current.updating(pausedByUser: false)
        }
        if current.status == .paused, userStops[taskID] == nil {
            pausingIDs.remove(taskID) // the pause is recorded, its worker is only tidying up
        }
        guard !isBeingStopped(taskID) else { return false }
        backgroundHandingOffIDs.remove(taskID)

        var (systemGoesOn, systemIsDone) = (false, false)
        // Reclaim removes chunk records. Only do it when a live foreground transfer can take over.
        if liveHandles[taskID] != nil {
            _ = await backgroundTransfer.cancelAndReclaim(taskID: taskID, flushCompleted: true)
        } else {
            // Only a download whose parts are together can be merged without a selection. The last one may just have arrived.
            _ = try? await backgroundTransfer.reconcilePendingChunks(forTaskID: taskID)
            if await !isFinishedWithoutSelection(taskID) {
                systemGoesOn = await backgroundTransfer.continueSystemDownload(taskID: taskID)
                systemIsDone = !systemGoesOn
                // It may have ended in between.
                if !systemGoesOn { _ = try? await backgroundTransfer.reconcilePendingChunks(forTaskID: taskID) }
            }
        }

        let progressBytes = await latestProgressDownloadedBytes(for: taskID, baseline: current.downloadedBytes)

        // No waiting between this check and the new status.
        guard let latest = tasksByID[taskID],
              isEligible(latest.status),
              DownloadStateMachine.canTransition(from: latest.status, to: .queued),
              !isBeingStopped(taskID) else {
            // It was stopped while it was being continued.
            if systemGoesOn, tasksByID[taskID]?.status == .paused { await settleSystemDownload(taskID) }
            // Another call may have left it to the system meanwhile, so don't lose what this one found out.
            if systemIsDone { await backgroundTransfer.finishSystemDownloadIfOver(taskID: taskID) }
            return false
        }

        let downloadedBytes = max(progressBytes ?? 0, latest.downloadedBytes)
        let exempt = bypassMeteredGuard ? true : latest.exemptFromNetworkGuard
        var updated: DownloadTaskRecord
        if latest.note == Self.backgroundReadyToMergeNote || latest.errorMessage != nil {
            updated = DownloadTaskRecord(
                id: latest.id,
                title: latest.title,
                platform: latest.platform,
                optionLabel: latest.optionLabel,
                status: .queued,
                flags: latest.flags,
                errorMessage: nil,
                createdAt: latest.createdAt,
                mediaKey: latest.mediaKey,
                sourceURL: latest.sourceURL,
                optionIndex: latest.optionIndex,
                savedTag: latest.savedTag,
                clipRange: latest.clipRange,
                pickedImageIndices: latest.pickedImageIndices,
                heldByNetwork: false,
                exemptFromNetworkGuard: exempt,
                workDirectory: latest.workDirectory,
                downloadedBytes: downloadedBytes,
                totalBytes: latest.totalBytes,
                savedURI: latest.savedURI,
                savedWhere: latest.savedWhere,
                note: latest.note == Self.backgroundReadyToMergeNote ? nil : latest.note,
                updatedAt: Date(),
                optionResolution: latest.optionResolution
            )
        } else {
            updated = latest.updating(
                status: .queued,
                heldByNetwork: false,
                exemptFromNetworkGuard: exempt,
                downloadedBytes: downloadedBytes
            )
        }
        if systemGoesOn { updated = updated.updating(status: .backgroundDownloading) } // no worker could do anything
        tasksByID[taskID] = updated
        await persistCurrent(updated)

        if (updated.totalBytes ?? 0) >= Self.longDownloadNotificationByteThreshold {
            requestNotificationAuthorizationIfNeeded()
        }

        if scheduleImmediately {
            await scheduleNextIfNeeded()
        }
        // Wi-Fi may have dropped again meanwhile, and no worker checks that for a system download.
        if systemGoesOn, !exempt, await netGuard.isBlocked { await pause(taskID: taskID, reason: .meteredNetwork) }
        if systemGoesOn { await settleSystemDownload(taskID) }
        // Its end was ignored until the new status was set.
        if systemGoesOn { await backgroundTransfer.finishSystemDownloadIfOver(taskID: taskID) }
        return !systemGoesOn
    }

    private func markBackgroundReadyToMerge(
        taskID: String,
        record: DownloadTaskRecord,
        estimatedBytes: Int64
    ) async {
        let resolvedTotal = max(record.totalBytes ?? 0, estimatedBytes)
        let resolvedDownloaded = max(record.downloadedBytes, resolvedTotal)
        let updated = record.updating(
            status: .backgroundDownloading,
            downloadedBytes: resolvedDownloaded,
            totalBytes: resolvedTotal > 0 ? resolvedTotal : nil,
            note: Self.backgroundReadyToMergeNote
        )
        tasksByID[taskID] = updated
        await persistCurrent(updated)
        guard tasksByID[taskID] == updated, !hasStopRequest(taskID) else { return }

        await progressStore.update(TaskProgress(
            taskID: LiveProgressStore.videoKey(for: taskID),
            fractionCompleted: 1.0,
            downloadedBytes: resolvedDownloaded,
            totalBytes: resolvedTotal > 0 ? resolvedTotal : nil,
            speedBytesPerSecond: 0,
            stageLabel: Self.backgroundReadyToMergeNote
        ))
        await notifier.notifyBackgroundReadyToMerge(taskID: taskID, title: record.title)
    }

    private func estimatedTaskTotalBytes(for record: DownloadTaskRecord) async -> Int64 {
        let recordBytes = max(0, record.totalBytes ?? 0)
        guard !record.workDirectory.isEmpty else { return recordBytes }
        let workDir = URL(fileURLWithPath: record.workDirectory, isDirectory: true)
        let diskBytes = await Self.workDirectoryMediaBytes(at: workDir)
        return max(recordBytes, diskBytes)
    }

    private static func workDirectoryMediaBytes(at workDir: URL) async -> Int64 {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(
                at: workDir,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                return Int64(0)
            }
            var total: Int64 = 0
            for url in items {
                let ext = url.pathExtension.lowercased()
                if ext == "vdstate" || ext == "json" || ext == "xml" || ext == "srt" || ext == "vtt" || ext == "ass" {
                    continue
                }
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      let size = values.fileSize,
                      size > 0 else {
                    continue
                }
                total += Int64(size)
            }
            return total
        }.value
    }

    private func latestProgressDownloadedBytes(for taskID: String, baseline: Int64) async -> Int64? {
        let snapshot = await progressStore.snapshot()
        let entry = snapshot[LiveProgressStore.videoKey(for: taskID)] ?? snapshot[taskID]
        guard let bytes = entry?.downloadedBytes, bytes > baseline else { return nil }
        return bytes
    }

    // MARK: - Disk Space Preflight & Ready Artifact Helpers

    /// Minimum free bytes required before merging two downloaded streams (`1.15 * (video + audio)`).
    public static func requiredMergeBytes(videoSize: Int64, audioSize: Int64) -> Int64 {
        let combined = max(0, videoSize) + max(0, audioSize)
        guard combined > 0 else { return 0 }
        return Int64(ceil(Double(combined) * 1.15))
    }

    /// Queries available volume capacity using `volumeAvailableCapacityForImportantUsageKey`
    /// (falling back to `volumeAvailableCapacityKey` if unavailable).
    public static func defaultAvailableDiskSpace(at directory: URL) -> Int64? {
        var probe = directory
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage,
           important >= 0 {
            return important
        }
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let available = values.volumeAvailableCapacity,
           available >= 0 {
            return Int64(available)
        }
        return nil
    }

    private static func fileSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attrs[.size] as? NSNumber else {
            return 0
        }
        return number.int64Value
    }

    private static func removeFileIfExists(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func readyArtifactManifestURL(in workDir: URL) -> URL {
        workDir.appendingPathComponent(readyArtifactManifestName, isDirectory: false)
    }

    private func commitCheckpoint(_ artifact: ReadyMergedArtifact, inputs: [URL], workDir: URL) throws {
        pendingCheckpoints[artifact.taskID] = (artifact, inputs)
        try Self.saveReadyArtifact(artifact, in: workDir)
        pendingCheckpoints.removeValue(forKey: artifact.taskID)
        let output = workDir.appendingPathComponent(artifact.filename).standardizedFileURL
        for input in inputs where input.standardizedFileURL != output {
            Self.removeFileIfExists(input)
        }
    }

    private static func saveReadyArtifact(_ artifact: ReadyMergedArtifact, in workDir: URL) throws {
        let manifestURL = readyArtifactManifestURL(in: workDir)
        let data = try JSONEncoder().encode(artifact)
        try data.write(to: manifestURL, options: .atomic)
        let committed = try Data(contentsOf: manifestURL)
        guard committed == data,
              try JSONDecoder().decode(ReadyMergedArtifact.self, from: committed).fileSizeBytes > 0,
              fileSize(at: workDir.appendingPathComponent(artifact.filename)) == artifact.fileSizeBytes else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func loadVerifiedReadyArtifact(in workDir: URL) -> ReadyMergedArtifact? {
        let manifestURL = readyArtifactManifestURL(in: workDir)
        guard let data = try? Data(contentsOf: manifestURL),
              let artifact = try? JSONDecoder().decode(ReadyMergedArtifact.self, from: data),
              artifact.fileSizeBytes > 0,
              !artifact.filename.isEmpty else {
            return nil
        }
        let targetURL = workDir.appendingPathComponent(artifact.filename, isDirectory: false)
        guard FileManager.default.fileExists(atPath: targetURL.path),
              fileSize(at: targetURL) == artifact.fileSizeBytes else {
            removeFileIfExists(manifestURL)
            return nil
        }
        return artifact
    }

    private func updateStageProgress(taskID: String, fraction: Double, stage: String) {
        let key = LiveProgressStore.videoKey(for: taskID)
        let downloaded = tasksByID[taskID]?.downloadedBytes ?? 0
        let total = tasksByID[taskID]?.totalBytes
        Task.detached(priority: .utility) { [progressStore] in
            await progressStore.update(TaskProgress(
                taskID: key,
                fractionCompleted: fraction,
                downloadedBytes: downloaded,
                totalBytes: total,
                speedBytesPerSecond: 0,
                stageLabel: stage
            ))
        }
    }

    private func reportPostProcessProgress(taskID: String, fraction: Double, stage: String) async {
        let clamped = min(max(fraction, 0), 1)
        let record = tasksByID[taskID]
        let downloaded = record?.downloadedBytes ?? 0
        let total = record?.totalBytes
        await progressStore.update(TaskProgress(
            taskID: LiveProgressStore.videoKey(for: taskID),
            fractionCompleted: clamped,
            downloadedBytes: downloaded,
            totalBytes: total,
            speedBytesPerSecond: 0,
            stageLabel: stage
        ))
        let now = CFAbsoluteTimeGetCurrent()
        let last = lastContinuedProgressReportAt[taskID] ?? 0
        if clamped >= 1.0 || (now - last) >= Self.postProcessProgressMinIntervalSeconds {
            lastContinuedProgressReportAt[taskID] = now
            await backgroundTransfer.updateContinuedProgress(
                taskID: taskID,
                completedBytes: Int64(clamped * 1000),
                totalBytes: 1000
            )
        }
    }

    // Store calls can finish out of order. A late writer repairs the row with the
    // current snapshot (or deletion) before returning and never emits its stale event.
    private func persistCurrent(_ record: DownloadTaskRecord) async {
        var snapshot = record
        while true {
            // A stopped worker saves its own stop. GRDB refuses to write from a cancelled task, so use a new one.
            await Task { [store, snapshot] in try? await store.upsertTask(snapshot) }.value
            guard let current = tasksByID[record.id] else {
                await Task { [store] in try? await store.deleteTask(id: record.id) }.value
                return
            }
            if current == snapshot {
                if current == record { broadcast(.taskUpdated(record)) }
                return
            }
            snapshot = current
        }
    }

    private func persistTransition(
        taskID: String,
        to nextStatus: DownloadStatus,
        savedTag: String? = nil,
        heldByNetwork: Bool? = nil,
        exemptFromNetworkGuard: Bool? = nil,
        downloadedBytes: Int64? = nil,
        totalBytes: Int64? = nil,
        savedURI: String? = nil,
        savedWhere: String? = nil,
        note: String? = nil,
        errorMessage: String? = nil
    ) async {
        guard let current = tasksByID[taskID] else { return }
        guard DownloadStateMachine.canTransition(from: current.status, to: nextStatus) else {
            return
        }
        let updated = current.updating(
            status: nextStatus,
            savedTag: savedTag,
            heldByNetwork: heldByNetwork,
            exemptFromNetworkGuard: exemptFromNetworkGuard,
            downloadedBytes: downloadedBytes,
            totalBytes: totalBytes,
            savedURI: savedURI,
            savedWhere: savedWhere,
            note: note,
            errorMessage: errorMessage
        )
        tasksByID[taskID] = updated
        await persistCurrent(updated)
    }

    private func prepareWorkDirectory(_ url: URL) async throws {
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            var mutableURL = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutableURL.setResourceValues(values)
        }.value
    }

    private func cleanupWorkArtifacts(for record: DownloadTaskRecord) async {
        approvedPhotoRetries.remove(record.id)
        userStops.removeValue(forKey: record.id)
        pendingCheckpoints.removeValue(forKey: record.id)
        let workPath = record.workDirectory
        if liveHandles.removeValue(forKey: record.id) != nil,
           let args = try? BridgeJSONCodec.encodeObject(["task_id": record.id, "work_dir": workPath]) {
            _ = try? await pythonRuntime.call(function: PythonBridgeFunction.disposeTask, argsJSON: args)
        }
        if !workPath.isEmpty {
            await Task.detached(priority: .utility) { [paths] in
                NativeMediaSaver.clearReceipts(paths: paths, taskID: record.id)
                guard let url = paths.ownedWorkDirectory(for: record) else { return }
                if FileManager.default.fileExists(atPath: url.path) {
                    try? FileManager.default.removeItem(at: url)
                }
            }.value
        }
        try? await store.deleteChunks(taskID: record.id)
    }

    private func ensureNetGuardObserverStarted() {
        guard netGuardObserverTask == nil else { return }
        netGuardObserverTask = Task.detached(priority: .utility) { [weak self, netGuard] in
            let stream = await netGuard.stateStream()
            for await state in stream {
                guard !Task.isCancelled, let self else { break }
                let blocked = await netGuard.isBlocked
                if blocked {
                    await self.pauseAll(reason: .meteredNetwork)
                } else if state != .offline {
                    await self.resumeHeldByNetwork()
                }
            }
        }
    }

    private func orderedTasks() -> [DownloadTaskRecord] {
        orderedIDs.compactMap { tasksByID[$0] }
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func broadcast(_ event: DownloadQueueEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }
}

// MARK: - Private Wire Types & Errors

/// Lock-protected 4 Hz progress throttle shared across post-processing callbacks.
private final class PostProcessProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private let minIntervalSeconds: CFAbsoluteTime
    private var hasEmitted = false
    private var lastEmitTime: CFAbsoluteTime = 0

    init(minIntervalSeconds: CFAbsoluteTime) {
        self.minIntervalSeconds = minIntervalSeconds
    }

    func shouldEmit(fraction: Double) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        if !hasEmitted || fraction >= 1.0 || (now - lastEmitTime) >= minIntervalSeconds {
            hasEmitted = true
            lastEmitTime = now
            return true
        }
        return false
    }
}

private struct GallerySave: Codable {
    let taskID: String
    let mediaKey: String
    let source: String
    let title: String
    let tag: String
    let index: Int
    let count: Int
    let files: [URL]
    let pairs: [LivePhotoPairPath]
    let note: String?

    static func load(for record: DownloadTaskRecord, in directory: URL) throws -> Self? {
        let url = directory.appendingPathComponent(".gallery-save.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let saved = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url)).relocated(into: directory)
        let inputs = saved.files + saved.pairs.flatMap { [$0.photoURL, $0.videoURL] }
        let root = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard saved.taskID == record.id, saved.mediaKey == record.mediaKey, !saved.mediaKey.isEmpty,
              saved.source == record.sourceURL, !saved.source.isEmpty, saved.title == record.title,
              inputs.allSatisfy({ $0.isFileURL && $0.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root) })
        else { throw QueueControlError.expiredSelection }
        return saved
    }

    private func relocated(into directory: URL) -> Self {
        func move(_ url: URL) -> URL {
            URL(fileURLWithPath: StoragePaths.relocated(url.path, into: directory), isDirectory: false)
        }
        return Self(taskID: taskID, mediaKey: mediaKey, source: source, title: title, tag: tag, index: index,
                    count: count, files: files.map(move),
                    pairs: pairs.map { LivePhotoPairPath(photoURL: move($0.photoURL), videoURL: move($0.videoURL)) }, note: note)
    }
}

private enum QueueControlError: Error, LocalizedError {
    case interrupted
    case expiredSelection
    case downloadFailed(String)
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)

    var errorDescription: String? {
        switch self {
        case .expiredSelection:
            return "下载选项已失效，已保留下载进度。请重新解析原链接并选择格式。"
        case .interrupted:
            return "已中断"
        case .downloadFailed(let message):
            return message
        case .insufficientDiskSpace(let requiredBytes, let availableBytes):
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            let requiredText = formatter.string(fromByteCount: requiredBytes)
            let availableText = formatter.string(fromByteCount: max(0, availableBytes))
            return "存储空间不足，合并音视频至少需要 \(requiredText)（当前可用 \(availableText)）。已保留下载好的音视频文件，清理空间后点重试即可直接合并"
        }
    }
}

private struct ReadyMergedArtifact: Codable, Sendable {
    let ordinaryVideo: Bool?
    let exportPlan: MediaPostProcessor.ExportPlan?
    // Legacy manifests lack these fields and cannot establish ownership after a restart.
    let taskID: String
    let mediaKey: String
    let sourceURL: String
    let filename: String
    let fileSizeBytes: Int64
    let title: String
    let tag: String
    let usedIndex: Int
    let fileExtension: String
    let subs: [RawSubtitleItem]
    let danmakuXMLPath: String?
    let burnedDanmaku: Bool
    let notes: [String]
}

private struct RawDownloadResult: Decodable {
    let extractAudio: Bool?
    let audioOnly: Bool?
    let video_key: String?
    let files: [String]?
    let subs: [RawSubtitleItem]?
    let title: String?
    let tag: String?
    let index: Int?
    let fallback: String?
    let ext: String?
    let note: String?
    let gallery: Bool?
    let count: Int?
    let images: Int?
    let numbers: [Int]?
    let gif: Int?
    let photoMovie: Bool?
    let live_pairs: [RawLivePhotoPair]?
    let error: String?
    let cancelled: Bool?
}

private struct RawSubtitleItem: Codable, Sendable {
    let path: String
    let lang: String
    let ext: String?
}

private struct RawLivePhotoPair: Decodable {
    let photo: String
    let video: String
    let number: Int?
}

private struct RawCoverResult: Decodable {
    let path: String?
    let ext: String?
    let error: String?
}

private struct RawDanmakuPrepare: Decodable {
    let xml: String?
    let layout: String?
    let count: Int?
    let error: String?
}
