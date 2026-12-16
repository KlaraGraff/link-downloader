import Foundation
#if canImport(BackgroundTasks) && os(iOS)
import BackgroundTasks
#endif
#if canImport(UIKit) && os(iOS)
import UIKit
#endif

/// Three-tier background download transfer manager (PLAN.md §8 / §15.2):
/// - Tier 1 (iOS 26+): `BGContinuedProcessingTaskRequest` (`.queue`), updates `task.progress`, escalates to Tier 2 on expiration.
/// - Tier 2: `handoff_export` -> slice <= 8 MB (or `http_chunk_size`) -> batch background `URLSessionDownloadTask` ->
///   sync move into `work/<id>/bg/` & record in `bg_chunks` -> `reconcilePendingChunks` write back to `.part` & `handoff_import`.
/// - Tier 3: `UIApplication.beginBackgroundTask` fallback pause + local notification ("回到 App 继续下载").
public final class LiveBackgroundTransfer: BackgroundTransfer, @unchecked Sendable {
    public static let defaultSessionIdentifier = "io.github.klaragraff.linkdownloader.bgtransfer"
    public static let defaultContinuedIdentifierPrefix = "io.github.klaragraff.linkdownloader.download"
    public static let maxDefaultChunkBytes: Int64 = 8 * 1024 * 1024

    public typealias ContinuedTaskRegistrar = @Sendable (_ identifier: String) -> Bool
    public typealias ContinuedTaskSubmitter = @Sendable (_ identifier: String, _ title: String, _ subtitle: String) throws -> Void

    private static let processRegistrationLock = NSLock()
    private static var processRegisteredIdentifiers: Set<String> = []

    private let store: any DownloadStore
    private let pythonRuntime: any PythonRuntime
    private let progressStore: any ProgressStore
    private let netGuard: any NetGuard
    private let notifier: any NotificationDelivering
    private let paths: StoragePaths
    private let sessionIdentifier: String
    private let continuedIdentifierPrefix: String
    private let customSessionConfiguration: URLSessionConfiguration?
    private let customContinuedTaskRegistrar: ContinuedTaskRegistrar?
    private let customContinuedTaskSubmitter: ContinuedTaskSubmitter?

    private let stateLock = NSLock()
    private var backgroundCompletionHandlers: [String: @Sendable () -> Void] = [:]
    private var continuedTaskTitles: [String: String] = [:]
    private var customRegisteredContinuedIdentifiers: Set<String> = []
    #if canImport(BackgroundTasks) && os(iOS)
    private var activeContinuedTasks: [String: AnyObject] = [:] // holds BGContinuedProcessingTask on iOS 26+
    #endif
    private var onTier3PauseTask: (@Sendable (String) async -> Void)?
    private var onSuspendForHandoff: (@Sendable (String) async -> Bool)?
    private var onChunksReconciled: (@Sendable (_ taskIDs: [String], _ waitForCompletion: Bool) async -> Void)?

    private let delegateQueue: OperationQueue
    private let pendingDelegateWrites = DispatchGroup()
    private var delegateProxy: BackgroundSessionDelegateProxy?
    private var session: URLSession?

    public init(
        store: any DownloadStore,
        pythonRuntime: any PythonRuntime,
        progressStore: any ProgressStore,
        netGuard: any NetGuard,
        notifier: any NotificationDelivering = LocalNotifier(),
        paths: StoragePaths = .live(),
        sessionIdentifier: String = LiveBackgroundTransfer.defaultSessionIdentifier,
        continuedIdentifierPrefix: String = LiveBackgroundTransfer.defaultContinuedIdentifierPrefix,
        sessionConfiguration: URLSessionConfiguration? = nil,
        continuedTaskRegistrar: ContinuedTaskRegistrar? = nil,
        continuedTaskSubmitter: ContinuedTaskSubmitter? = nil
    ) {
        self.store = store
        self.pythonRuntime = pythonRuntime
        self.progressStore = progressStore
        self.netGuard = netGuard
        self.notifier = notifier
        self.paths = paths
        self.sessionIdentifier = sessionIdentifier
        self.continuedIdentifierPrefix = continuedIdentifierPrefix
        self.customSessionConfiguration = sessionConfiguration
        self.customContinuedTaskRegistrar = continuedTaskRegistrar
        self.customContinuedTaskSubmitter = continuedTaskSubmitter

        let queue = OperationQueue()
        queue.name = "io.github.klaragraff.linkdownloader.bgtransfer.delegate"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        self.delegateQueue = queue
    }

    deinit {
        session?.invalidateAndCancel()
    }

    /// Optional hook wired by `LiveDownloadQueue` so Tier 1 expiration -> Tier 3 fallback can pause tasks cleanly.
    public func setTier3PauseHandler(_ handler: @escaping @Sendable (String) async -> Void) {
        stateLock.lock()
        onTier3PauseTask = handler
        stateLock.unlock()
    }

    /// Optional hook wired by `LiveDownloadQueue` so Tier 2 handoff suspends the active worker
    /// cleanly (preserving `work/<taskID>/` and `bg_chunks`) BEFORE cancelling Python.
    /// Returns `true` if the task is eligible and suspended for handoff, or `false` if the task
    /// cannot be handed off (for example, already in `.merging`, `.converting`, `.burning`,
    /// `.saving`, or `.finishing`).
    public func setHandoffSuspendHandler(_ handler: @escaping @Sendable (String) async -> Bool) {
        stateLock.lock()
        onSuspendForHandoff = handler
        stateLock.unlock()
    }

    /// Optional hook wired by `LiveDownloadQueue` to automatically resume and finish tasks
    /// (muxing, saving to Photos/Files, history, cleanup, and completion notification) once
    /// all of their background `URLSession` chunks have been reconciled.
    public func setReconciliationCompletionHandler(
        _ handler: @escaping @Sendable (_ taskIDs: [String], _ waitForCompletion: Bool) async -> Void
    ) {
        stateLock.lock()
        onChunksReconciled = handler
        stateLock.unlock()
    }

    // MARK: - Tier 1: iOS 26+ BGContinuedProcessingTask

    /// Retained for source compatibility. Do NOT register the literal wildcard `.*` at launch:
    /// on iOS 26+, `BGTaskSchedulerPermittedIdentifiers` holds the wildcard `...download.*`,
    /// while each concrete `...download.<taskID>` handler is exempt from pre-launch registration
    /// and is registered on demand right before `submit(request)` in `beginContinuedProcessing`.
    public func registerContinuedProcessingHandler() {
        // Intentionally a no-op: concrete identifiers are registered lazily per task before submit.
    }

    public func beginContinuedProcessing(taskID: String, title: String) async {
        stateLock.withLock {
            continuedTaskTitles[taskID] = title
        }

        let identifier = continuedIdentifier(for: taskID)
        let subtitle = "正在下载"

        if let registrar = customContinuedTaskRegistrar {
            let alreadyRegistered = stateLock.withLock {
                customRegisteredContinuedIdentifiers.contains(identifier)
            }
            let registered: Bool
            if alreadyRegistered {
                registered = true
            } else {
                registered = registrar(identifier)
                if registered {
                    _ = stateLock.withLock {
                        customRegisteredContinuedIdentifiers.insert(identifier)
                    }
                }
            }
            guard registered else {
                // Registration rejected; fall back cleanly to Tier 2 (URLSession) / Tier 3 (beginBackgroundTask).
                return
            }
            if let submitter = customContinuedTaskSubmitter {
                do {
                    try submitter(identifier, title, subtitle)
                } catch {
                    // Best-effort Tier 1; Tier 2/3 will take over.
                }
            }
            return
        }

        #if canImport(BackgroundTasks) && os(iOS)
        if #available(iOS 26.0, *) {
            guard registerSystemContinuedTaskIfNeeded(identifier: identifier) else {
                // Wildcard not advertised or registration rejected; fall back cleanly to Tier 2/3 without crashing.
                return
            }
            if let submitter = customContinuedTaskSubmitter {
                do {
                    try submitter(identifier, title, subtitle)
                } catch {
                    // Best-effort Tier 1; Tier 2/3 will take over.
                }
                return
            }
            let request = BGContinuedProcessingTaskRequest(
                identifier: identifier,
                title: title,
                subtitle: subtitle
            )
            request.strategy = .queue
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                // Best-effort Tier 1: system may reject in Simulator or under load; Tier 2/3 will take over.
            }
        }
        #endif
    }

    #if canImport(BackgroundTasks) && os(iOS)
    @available(iOS 26.0, *)
    private func registerSystemContinuedTaskIfNeeded(identifier: String) -> Bool {
        Self.processRegistrationLock.lock()
        defer { Self.processRegistrationLock.unlock() }

        if Self.processRegisteredIdentifiers.contains(identifier) {
            return true
        }
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak self] bgTask in
            guard let self, let continuedTask = bgTask as? BGContinuedProcessingTask else {
                bgTask.setTaskCompleted(success: false)
                return
            }
            self.attachContinuedTask(continuedTask)
        }
        if ok {
            Self.processRegisteredIdentifiers.insert(identifier)
        }
        return ok
    }
    #endif

    public func updateContinuedProgress(taskID: String, completedBytes: Int64, totalBytes: Int64) async {
        #if canImport(BackgroundTasks) && os(iOS)
        if #available(iOS 26.0, *) {
            let task = stateLock.withLock { activeContinuedTasks[taskID] as? BGContinuedProcessingTask }
            guard let task else { return }
            let safeTotal = max(1, totalBytes)
            let safeDone = min(max(0, completedBytes), safeTotal)
            task.progress.totalUnitCount = safeTotal
            task.progress.completedUnitCount = safeDone
        }
        #endif
    }

    public func endContinuedProcessing(taskID: String, success: Bool) async {
        #if canImport(BackgroundTasks) && os(iOS)
        if #available(iOS 26.0, *) {
            let task: BGContinuedProcessingTask? = stateLock.withLock {
                let removed = activeContinuedTasks.removeValue(forKey: taskID) as? BGContinuedProcessingTask
                continuedTaskTitles.removeValue(forKey: taskID)
                return removed
            }
            if let task {
                task.setTaskCompleted(success: success)
            } else {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: continuedIdentifier(for: taskID))
            }
        } else {
            _ = stateLock.withLock {
                continuedTaskTitles.removeValue(forKey: taskID)
            }
        }
        #else
        _ = stateLock.withLock {
            continuedTaskTitles.removeValue(forKey: taskID)
        }
        #endif
    }

    #if canImport(BackgroundTasks) && os(iOS)
    @available(iOS 26.0, *)
    private func attachContinuedTask(_ task: BGContinuedProcessingTask) {
        let prefixWithDot = "\(continuedIdentifierPrefix)."
        let taskID: String
        if task.identifier.hasPrefix(prefixWithDot) {
            taskID = String(task.identifier.dropFirst(prefixWithDot.count))
        } else {
            taskID = task.identifier
        }

        stateLock.lock()
        activeContinuedTasks[taskID] = task
        stateLock.unlock()

        task.expirationHandler = { [weak self] in
            guard let self else {
                task.setTaskCompleted(success: false)
                return
            }
            Task.detached(priority: .utility) {
                let pauseHandler: (@Sendable (String) async -> Void)? = self.stateLock.withLock {
                    self.activeContinuedTasks.removeValue(forKey: taskID)
                    return self.onTier3PauseTask
                }

                // Escalate from Tier 1 -> Tier 2 (URLSession background chunks).
                let eligible: Bool
                let handedOff: Bool
                do {
                    let outcome = try await self.prepareHandoffDetailed(taskID: taskID)
                    eligible = outcome.eligible
                    handedOff = !outcome.ranges.isEmpty
                } catch {
                    eligible = true
                    handedOff = false
                }

                // If Tier 2 cannot handle this stream (e.g. HLS/DASH), escalate to Tier 3.
                if eligible && !handedOff {
                    await pauseHandler?(taskID)
                    await self.notifier.notifyBackgroundPaused(pausedCount: 1)
                } else if !eligible {
                    // Post-processing stages (`.merging`/`.converting`/`.burning`) are ineligible for
                    // Tier 2 URLSession handoff; gracefully pause on Tier 1 expiration to preserve `work/`.
                    // Non-pausable stages (`.saving`/`.finishing`) safely ignore `pause`.
                    await pauseHandler?(taskID)
                }
                task.setTaskCompleted(success: false)
            }
        }
    }
    #endif

    private func isContinuedProcessingActive(for taskID: String) -> Bool {
        #if canImport(BackgroundTasks) && os(iOS)
        stateLock.lock()
        let active = activeContinuedTasks[taskID] != nil
        stateLock.unlock()
        return active
        #else
        return false
        #endif
    }

    private func continuedIdentifier(for taskID: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let sanitized = taskID.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return "\(continuedIdentifierPrefix).\(String(sanitized))"
    }

    // MARK: - Tier 2: URLSession Background Handoff

    /// Splits arbitrary `[startOffset, endOffset)` ranges into contiguous sub-ranges of size <= `maxChunkBytes` (<= 8 MB).
    public static func sliceRanges(
        _ ranges: [BackgroundChunkRange],
        maxChunkBytes: Int64 = LiveBackgroundTransfer.maxDefaultChunkBytes
    ) -> [BackgroundChunkRange] {
        let limit: Int64
        if maxChunkBytes <= 0 {
            limit = maxDefaultChunkBytes
        } else {
            limit = min(maxChunkBytes, maxDefaultChunkBytes)
        }
        var result: [BackgroundChunkRange] = []
        for range in ranges {
            guard range.endOffset > range.startOffset else { continue }
            var cursor = range.startOffset
            while cursor < range.endOffset {
                let end = min(cursor + limit, range.endOffset)
                result.append(BackgroundChunkRange(
                    streamIndex: range.streamIndex,
                    startOffset: cursor,
                    endOffset: end
                ))
                cursor = end
            }
        }
        return result
    }

    public func prepareHandoff(taskID: String) async throws -> [BackgroundChunkRange] {
        let (_, ranges) = try await prepareHandoffDetailed(taskID: taskID)
        return ranges
    }

    private func prepareHandoffDetailed(taskID: String) async throws -> (eligible: Bool, ranges: [BackgroundChunkRange]) {
        // 1. Suspend the queue worker for background handoff BEFORE cancelling Python so the queue
        //    never misclassifies the interruption as a user cancellation or deletes `work/<taskID>/`.
        let suspendHandler = stateLock.withLock { onSuspendForHandoff }
        if let suspendHandler {
            let eligible = await suspendHandler(taskID)
            guard eligible else {
                return (false, [])
            }
        }

        // 2. Signal Python to stop writing to `.part` / `.vdstate` (idempotent if already cancelled by suspendHandler).
        await pythonRuntime.cancelTask(taskID: taskID)

        // 3. Export remaining direct-URL stream plans from Python `ios_bridge.handoff_export`.
        let argsJSON = try BridgeJSONCodec.encodeObject(["task_id": taskID])
        let raw = try await pythonRuntime.call(function: PythonBridgeFunction.handoffExport, argsJSON: argsJSON)
        let payload = try Self.decodeHandoffExport(from: raw)
        guard payload.supportsBackgroundHandoff, !payload.streams.isEmpty else {
            return (true, [])
        }

        // Reconcile any previously completed chunks before scheduling fresh slices.
        _ = try? await reconcilePendingChunks(forTaskID: taskID)

        // 4. Slice remaining ranges <= 8 MB (or yt-dlp `http_chunk_size`) and persist rows in `bg_chunks`.
        var chunkRecordsToInsert: [BackgroundChunkRecord] = []
        var streamMetaByKey: [ChunkMatchKey: HandoffStreamPlan] = [:]
        var allRanges: [BackgroundChunkRange] = []

        for stream in payload.streams {
            guard !stream.urlCandidates.isEmpty else { continue }
            let sliced = Self.sliceRanges(stream.remainingRanges, maxChunkBytes: stream.maxChunkBytes)
            for range in sliced {
                allRanges.append(range)
                let record = BackgroundChunkRecord(
                    id: 0,
                    taskID: taskID,
                    streamIndex: stream.streamIndex,
                    partFilePath: stream.partFilePath,
                    startOffset: range.startOffset,
                    endOffset: range.endOffset,
                    state: .pending
                )
                chunkRecordsToInsert.append(record)
                let key = ChunkMatchKey(
                    streamIndex: stream.streamIndex,
                    startOffset: range.startOffset,
                    endOffset: range.endOffset
                )
                streamMetaByKey[key] = stream
            }
        }

        guard !chunkRecordsToInsert.isEmpty else { return (true, []) }
        try await store.insertChunks(chunkRecordsToInsert)

        // 5. Fetch back inserted `.pending` rows (with SQLite AUTOINCREMENT ids) and batch-enqueue URLSessionDownloadTasks.
        let pendingRows = try await store.fetchChunks(taskID: taskID, states: [.pending])
        let allowsExpensive = !(await netGuard.isBlocked)
        let urlSession = getOrCreateURLSession(allowsExpensive: allowsExpensive)

        for chunk in pendingRows {
            let matchKey = ChunkMatchKey(
                streamIndex: chunk.streamIndex,
                startOffset: chunk.startOffset,
                endOffset: chunk.endOffset
            )
            guard let stream = streamMetaByKey[matchKey],
                  let firstURLString = stream.urlCandidates.first,
                  let url = URL(string: firstURLString) else {
                continue
            }

            let downloadTask = createDownloadTask(
                in: urlSession,
                url: url,
                headers: stream.headers,
                chunk: chunk,
                urlCandidates: stream.urlCandidates,
                urlIndex: 0,
                allowsExpensive: allowsExpensive
            )
            try await store.markChunkDownloading(chunkID: chunk.id, sessionTaskIdentifier: downloadTask.taskIdentifier)
            downloadTask.resume()
        }

        return (true, allRanges)
    }

    public func handleBackgroundSessionEvents(
        identifier: String,
        completionHandler: @escaping @Sendable () -> Void
    ) async {
        stateLock.withLock {
            backgroundCompletionHandlers[identifier] = completionHandler
        }

        let allowsExpensive = !(await netGuard.isBlocked)
        _ = getOrCreateURLSession(allowsExpensive: allowsExpensive)

        if identifier != sessionIdentifier {
            // Unknown identifier: complete immediately so iOS does not penalize the app.
            let handler = popCompletionHandler(for: identifier)
            await MainActor.run { handler?() }
        }
    }

    public func reconcilePendingChunks() async throws -> Int {
        let (totalReconciled, readyTaskIDs) = try await reconcilePendingChunksInternal()
        if !readyTaskIDs.isEmpty {
            let handler = stateLock.withLock { onChunksReconciled }
            await handler?(readyTaskIDs, false)
        }
        return totalReconciled
    }

    private func reconcilePendingChunksInternal() async throws -> (count: Int, readyTaskIDs: [String]) {
        await waitForPendingDelegateWrites()

        let taskIDs: [String]
        if let grdbStore = store as? GRDBDownloadStore {
            taskIDs = try await grdbStore.fetchTaskIDsWithChunks(states: [.completed])
        } else {
            let allTasks = try await store.fetchAllTasks()
            taskIDs = allTasks.map(\.id)
        }

        var totalReconciled = 0
        var readyTaskIDs: [String] = []
        for taskID in taskIDs {
            let count = try await reconcilePendingChunks(forTaskID: taskID)
            totalReconciled += count
            if count > 0 {
                let allChunks = (try? await store.fetchChunks(taskID: taskID, states: nil)) ?? []
                let hasInFlight = allChunks.contains { $0.state == .pending || $0.state == .downloading }
                if !hasInFlight {
                    readyTaskIDs.append(taskID)
                }
            }
        }
        return (totalReconciled, readyTaskIDs)
    }

    public func reconcilePendingChunks(forTaskID taskID: String) async throws -> Int {
        await waitForPendingDelegateWrites()

        let completedChunks = try await store.fetchChunks(taskID: taskID, states: [.completed])
        guard !completedChunks.isEmpty else { return 0 }

        // Perform all file I/O on a `.utility` background task (never main thread).
        let (doneRanges, reconciledIDs, filesToCleanup): ([HandoffDoneRange], [Int64], [URL]) =
            try await Task.detached(priority: .utility) {
                var ranges: [HandoffDoneRange] = []
                var ids: [Int64] = []
                var cleanupURLs: [URL] = []

                let grouped = Dictionary(grouping: completedChunks, by: \.partFilePath)
                for (partPath, chunks) in grouped {
                    let sorted = chunks.sorted { $0.startOffset < $1.startOffset }
                    let partURL = URL(fileURLWithPath: partPath)
                    let fm = FileManager.default
                    let parentDir = partURL.deletingLastPathComponent()
                    try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: partPath) {
                        fm.createFile(atPath: partPath, contents: nil)
                    }

                    let writeHandle = try FileHandle(forUpdating: partURL)
                    defer { try? writeHandle.close() }

                    for chunk in sorted {
                        guard let localPath = chunk.localFilePath,
                              fm.fileExists(atPath: localPath) else {
                            continue
                        }
                        let localURL = URL(fileURLWithPath: localPath)
                        let expectedLen = chunk.endOffset - chunk.startOffset
                        let attrs = try fm.attributesOfItem(atPath: localPath)
                        let actualLen = (attrs[.size] as? NSNumber)?.int64Value ?? -1
                        guard expectedLen > 0, actualLen == expectedLen else {
                            continue
                        }

                        try writeHandle.seek(toOffset: UInt64(chunk.startOffset))
                        let readHandle = try FileHandle(forReadingFrom: localURL)
                        defer { try? readHandle.close() }

                        while true {
                            let block = try readHandle.read(upToCount: 256 * 1024)
                            guard let block, !block.isEmpty else { break }
                            try writeHandle.write(contentsOf: block)
                        }

                        ranges.append(HandoffDoneRange(
                            partFilePath: partPath,
                            startOffset: chunk.startOffset,
                            endOffset: chunk.endOffset
                        ))
                        ids.append(chunk.id)
                        cleanupURLs.append(localURL)
                    }

                    try writeHandle.synchronize()
                }
                return (ranges, ids, cleanupURLs)
            }.value

        guard !reconciledIDs.isEmpty else { return 0 }

        // Ensure embedded Python is initialized on cold background wakes before calling `handoff_import`.
        try? await pythonRuntime.start()

        // Notify Python `handoff_import` to atomically update `.part.vdstate` (and rename `.part` if complete).
        let rangePayload: [[String: Any]] = doneRanges.map { range in
            [
                "part_file_path": range.partFilePath,
                "start_offset": range.startOffset,
                "end_offset": range.endOffset
            ]
        }
        let importArgs = try BridgeJSONCodec.encodeObject([
            "task_id": taskID,
            "done_ranges": rangePayload
        ])
        let importResp = try await pythonRuntime.call(function: PythonBridgeFunction.handoffImport, argsJSON: importArgs)
        try BridgeJSONCodec.verifySuccess(from: importResp)

        try await store.markChunksReconciled(chunkIDs: reconciledIDs)

        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            for fileURL in filesToCleanup {
                try? fm.removeItem(at: fileURL)
            }
        }.value

        return reconciledIDs.count
    }

    // MARK: - Tier 3: `beginBackgroundTask` Fallback + Local Notification

    /// Called when the app transitions to background. Coordinates Tier 1 -> Tier 2 -> Tier 3 fallback.
    public func handleAppDidEnterBackground(
        activeTaskIDs: [String],
        onPauseTask: @escaping @Sendable (String) async -> Void
    ) async {
        guard !activeTaskIDs.isEmpty else { return }

        #if canImport(UIKit) && os(iOS)
        final class ExpirationFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var expired = false
            private var bgTaskID: UIBackgroundTaskIdentifier = .invalid

            func setTaskID(_ id: UIBackgroundTaskIdentifier) {
                lock.lock()
                bgTaskID = id
                lock.unlock()
            }

            func markExpired() -> UIBackgroundTaskIdentifier {
                lock.lock()
                expired = true
                let id = bgTaskID
                bgTaskID = .invalid
                lock.unlock()
                return id
            }

            func takeTaskID() -> UIBackgroundTaskIdentifier {
                lock.lock()
                let id = bgTaskID
                bgTaskID = .invalid
                lock.unlock()
                return id
            }

            var isExpired: Bool {
                lock.lock()
                let value = expired
                lock.unlock()
                return value
            }
        }

        let flag = ExpirationFlag()
        let bgID = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "LinkDownloader.BackgroundHandoff") {
                let idToEnd = flag.markExpired()
                if idToEnd != .invalid {
                    UIApplication.shared.endBackgroundTask(idToEnd)
                }
            }
        }
        flag.setTaskID(bgID)

        defer {
            let idToEnd = flag.takeTaskID()
            if idToEnd != .invalid {
                Task { @MainActor in
                    UIApplication.shared.endBackgroundTask(idToEnd)
                }
            }
        }
        #endif

        var pausedCount = 0
        for taskID in activeTaskIDs {
            if isContinuedProcessingActive(for: taskID) {
                continue
            }
            let eligible: Bool
            let handedOff: Bool
            do {
                let outcome = try await prepareHandoffDetailed(taskID: taskID)
                eligible = outcome.eligible
                handedOff = !outcome.ranges.isEmpty
            } catch {
                eligible = true
                handedOff = false
            }
            if !eligible {
                continue
            }
            if !handedOff {
                await onPauseTask(taskID)
                pausedCount += 1
            }
        }

        if pausedCount > 0 {
            await notifier.notifyBackgroundPaused(pausedCount: pausedCount)
        }
    }

    // MARK: - URLSession Management & Delegate Callbacks

    private func getOrCreateURLSession(allowsExpensive: Bool) -> URLSession {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let existing = session {
            return existing
        }

        let config: URLSessionConfiguration
        if let customSessionConfiguration {
            config = customSessionConfiguration
        } else {
            config = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
            config.isDiscretionary = false
            config.sessionSendsLaunchEvents = true
        }
        config.allowsExpensiveNetworkAccess = allowsExpensive

        let proxy = BackgroundSessionDelegateProxy(owner: self)
        let newSession = URLSession(configuration: config, delegate: proxy, delegateQueue: delegateQueue)
        self.delegateProxy = proxy
        self.session = newSession
        return newSession
    }

    private func createDownloadTask(
        in urlSession: URLSession,
        url: URL,
        headers: [String: String],
        chunk: BackgroundChunkRecord,
        urlCandidates: [String],
        urlIndex: Int,
        allowsExpensive: Bool
    ) -> URLSessionDownloadTask {
        var request = URLRequest(url: url)
        request.allowsExpensiveNetworkAccess = allowsExpensive
        for (key, value) in headers {
            if key.lowercased() == "range" { continue }
            request.setValue(value, forHTTPHeaderField: key)
        }
        if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        request.setValue("bytes=\(chunk.startOffset)-\(chunk.endOffset - 1)", forHTTPHeaderField: "Range")

        let task = urlSession.downloadTask(with: request)
        let meta = ChunkTaskMetadata(
            chunkID: chunk.id,
            taskID: chunk.taskID,
            streamIndex: chunk.streamIndex,
            startOffset: chunk.startOffset,
            endOffset: chunk.endOffset,
            partFilePath: chunk.partFilePath,
            headers: headers,
            urlCandidates: urlCandidates,
            urlIndex: urlIndex
        )
        if let data = try? JSONEncoder().encode(meta), let text = String(data: data, encoding: .utf8) {
            task.taskDescription = text
        }
        return task
    }

    /// Invoked synchronously on `delegateQueue` inside `urlSession(_:downloadTask:didFinishDownloadingTo:)`.
    /// MUST synchronously move `location` before returning so iOS does not delete the downloaded temp file.
    fileprivate func handleDownloadedFileSync(downloadTask: URLSessionDownloadTask, location: URL) {
        guard let description = downloadTask.taskDescription,
              let metaData = description.data(using: .utf8),
              let meta = try? JSONDecoder().decode(ChunkTaskMetadata.self, from: metaData) else {
            return
        }

        let expectedBytes = meta.endOffset - meta.startOffset
        if let httpResponse = downloadTask.response as? HTTPURLResponse {
            let validStatus = httpResponse.statusCode == 206
                || (httpResponse.statusCode == 200 && meta.startOffset == 0)
            guard validStatus else {
                recordChunkFailureAsync(meta: meta)
                return
            }
        }

        let fm = FileManager.default
        let bgDir = paths.backgroundChunksDirectory(forTaskID: meta.taskID)
        do {
            try fm.createDirectory(at: bgDir, withIntermediateDirectories: true)
            Self.excludeFromBackup(paths.workDirectory(forTaskID: meta.taskID))
            Self.excludeFromBackup(bgDir)

            let destName = "chunk_\(meta.chunkID)_\(meta.streamIndex)_\(meta.startOffset)_\(meta.endOffset).bin"
            let destURL = bgDir.appendingPathComponent(destName, isDirectory: false)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.moveItem(at: location, to: destURL)

            let attrs = try fm.attributesOfItem(atPath: destURL.path)
            let actualBytes = (attrs[.size] as? NSNumber)?.int64Value ?? -1
            guard actualBytes == expectedBytes else {
                try? fm.removeItem(at: destURL)
                recordChunkFailureAsync(meta: meta)
                return
            }

            pendingDelegateWrites.enter()
            Task.detached(priority: .utility) { [store, progressStore, pendingDelegateWrites] in
                defer { pendingDelegateWrites.leave() }
                try? await store.markChunkCompleted(chunkID: meta.chunkID, localFilePath: destURL.path)
                let allChunks = (try? await store.fetchChunks(taskID: meta.taskID, states: nil)) ?? []
                let total = allChunks.reduce(Int64(0)) { $0 + ($1.endOffset - $1.startOffset) }
                let done = allChunks
                    .filter { $0.state == .completed || $0.state == .reconciled }
                    .reduce(Int64(0)) { $0 + ($1.endOffset - $1.startOffset) }
                let fraction = total > 0 ? min(max(Double(done) / Double(total), 0), 1) : 0
                await progressStore.update(TaskProgress(
                    taskID: LiveProgressStore.videoKey(for: meta.taskID),
                    fractionCompleted: fraction,
                    downloadedBytes: done,
                    totalBytes: total > 0 ? total : nil,
                    speedBytesPerSecond: 0,
                    stageLabel: "后台下载中"
                ))
            }
        } catch {
            recordChunkFailureAsync(meta: meta)
        }
    }

    fileprivate func handleTaskError(task: URLSessionTask, error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        guard let description = task.taskDescription,
              let metaData = description.data(using: .utf8),
              let meta = try? JSONDecoder().decode(ChunkTaskMetadata.self, from: metaData) else {
            return
        }
        recordChunkFailureAsync(meta: meta)
    }

    internal func handleBackgroundSessionFinished(identifier: String) {
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let (_, readyTaskIDs) = (try? await self.reconcilePendingChunksInternal()) ?? (0, [])
            if !readyTaskIDs.isEmpty {
                let completionHandler = self.stateLock.withLock { self.onChunksReconciled }
                await completionHandler?(readyTaskIDs, true)
            }
            let handler = self.popCompletionHandler(for: identifier)
            await MainActor.run {
                handler?()
            }
        }
    }

    private func recordChunkFailureAsync(meta: ChunkTaskMetadata) {
        pendingDelegateWrites.enter()
        Task.detached(priority: .utility) { [weak self] in
            defer { self?.pendingDelegateWrites.leave() }
            guard let self else { return }
            try? await self.store.markChunkFailed(chunkID: meta.chunkID)

            // Retry once on the next candidate URL if available.
            let nextIndex = meta.urlIndex + 1
            if nextIndex < meta.urlCandidates.count,
               let nextURL = URL(string: meta.urlCandidates[nextIndex]) {
                let allowsExpensive = !(await self.netGuard.isBlocked)
                let urlSession = self.getOrCreateURLSession(allowsExpensive: allowsExpensive)
                let chunkRecord = BackgroundChunkRecord(
                    id: meta.chunkID,
                    taskID: meta.taskID,
                    streamIndex: meta.streamIndex,
                    partFilePath: meta.partFilePath,
                    startOffset: meta.startOffset,
                    endOffset: meta.endOffset,
                    state: .downloading
                )
                let retryTask = self.createDownloadTask(
                    in: urlSession,
                    url: nextURL,
                    headers: meta.headers,
                    chunk: chunkRecord,
                    urlCandidates: meta.urlCandidates,
                    urlIndex: nextIndex,
                    allowsExpensive: allowsExpensive
                )
                try? await self.store.markChunkDownloading(chunkID: meta.chunkID, sessionTaskIdentifier: retryTask.taskIdentifier)
                retryTask.resume()
            }
        }
    }

    private func popCompletionHandler(for identifier: String) -> (@Sendable () -> Void)? {
        stateLock.lock()
        let handler = backgroundCompletionHandlers.removeValue(forKey: identifier)
        stateLock.unlock()
        return handler
    }

    private func waitForPendingDelegateWrites() async {
        await withCheckedContinuation { continuation in
            pendingDelegateWrites.notify(queue: DispatchQueue.global(qos: .utility)) {
                continuation.resume()
            }
        }
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    // MARK: - Handoff Payload Decoder (supports camelCase & snake_case)

    private static func decodeHandoffExport(from rawJSON: String) throws -> HandoffExportPayload {
        if let direct = try? BridgeJSONCodec.decodePayload(HandoffExportPayload.self, from: rawJSON) {
            return direct
        }
        let snake = try BridgeJSONCodec.decodePayload(SnakeCaseHandoffExport.self, from: rawJSON)
        return snake.toDomain()
    }
}

// MARK: - `.part.vdstate` Utility (aligns with `app/fastdl.py`)

/// Helper mirroring `app/fastdl.py` `.part.vdstate` format:
/// `{"total": Int64, "segments": [[start, end, done], ...]}`.
/// Used for atomic interval subtraction and full-file completion checks.
public enum VDStateFile {
    public struct Segment: Equatable, Sendable {
        public var start: Int64
        public var end: Int64
        public var done: Int64

        public init(start: Int64, end: Int64, done: Int64) {
            self.start = start
            self.end = end
            self.done = done
        }

        public var remainingStart: Int64 { start + done }
        public var remainingLength: Int64 { max(0, end - remainingStart) }
    }

    public struct Snapshot: Equatable, Sendable {
        public var total: Int64
        public var segments: [Segment]

        public init(total: Int64, segments: [Segment]) {
            self.total = total
            self.segments = segments
        }

        public var isComplete: Bool {
            segments.allSatisfy { $0.remainingLength <= 0 }
        }
    }

    public static func read(at stateFileURL: URL) throws -> Snapshot {
        let data = try Data(contentsOf: stateFileURL)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let totalNum = obj["total"] as? NSNumber else {
            throw PythonBridgeError.decodingFailed("无效的 .vdstate 文件")
        }
        let rawSegments = (obj["segments"] as? [[NSNumber]]) ?? []
        let segments = rawSegments.compactMap { row -> Segment? in
            guard row.count >= 3 else { return nil }
            return Segment(start: row[0].int64Value, end: row[1].int64Value, done: row[2].int64Value)
        }
        return Snapshot(total: totalNum.int64Value, segments: segments)
    }

    public static func write(_ snapshot: Snapshot, to stateFileURL: URL) throws {
        let payload: [String: Any] = [
            "total": snapshot.total,
            "segments": snapshot.segments.map { [$0.start, $0.end, $0.done] }
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        let tmpURL = stateFileURL.appendingPathExtension("tmp")
        try data.write(to: tmpURL, options: .atomic)
        let fm = FileManager.default
        if fm.fileExists(atPath: stateFileURL.path) {
            _ = try fm.replaceItemAt(stateFileURL, withItemAt: tmpURL)
        } else {
            try fm.moveItem(at: tmpURL, to: stateFileURL)
        }
    }

    /// Subtracts completed `[startOffset, endOffset)` intervals from `segments` and writes back atomically.
    /// Returns the updated `Snapshot` (`isComplete == true` when zero bytes remain).
    @discardableResult
    public static func subtractCompletedRanges(
        _ doneRanges: [HandoffDoneRange],
        in stateFileURL: URL
    ) throws -> Snapshot {
        var snapshot = try read(at: stateFileURL)
        // Convert each segment into remaining half-open intervals [start+done, end).
        var remaining: [(Int64, Int64)] = snapshot.segments.compactMap { seg in
            let s = seg.start + seg.done
            return s < seg.end ? (s, seg.end) : nil
        }

        for done in doneRanges {
            let dStart = done.startOffset
            let dEnd = done.endOffset
            guard dEnd > dStart else { continue }
            var next: [(Int64, Int64)] = []
            for (rStart, rEnd) in remaining {
                if dEnd <= rStart || dStart >= rEnd {
                    next.append((rStart, rEnd))
                } else {
                    if dStart > rStart {
                        next.append((rStart, dStart))
                    }
                    if dEnd < rEnd {
                        next.append((dEnd, rEnd))
                    }
                }
            }
            remaining = next
        }

        snapshot.segments = remaining.map { Segment(start: $0.0, end: $0.1, done: 0) }
        try write(snapshot, to: stateFileURL)
        return snapshot
    }
}

// MARK: - Private Delegate & Wire Models

private final class BackgroundSessionDelegateProxy: NSObject, URLSessionDownloadDelegate {
    private weak var owner: LiveBackgroundTransfer?

    init(owner: LiveBackgroundTransfer) {
        self.owner = owner
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        owner?.handleDownloadedFileSync(downloadTask: downloadTask, location: location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            owner?.handleTaskError(task: task, error: error)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        owner?.handleBackgroundSessionFinished(identifier: identifier)
    }
}

private struct ChunkMatchKey: Hashable {
    let streamIndex: Int
    let startOffset: Int64
    let endOffset: Int64
}

private struct ChunkTaskMetadata: Codable {
    let chunkID: Int64
    let taskID: String
    let streamIndex: Int
    let startOffset: Int64
    let endOffset: Int64
    let partFilePath: String
    let headers: [String: String]
    let urlCandidates: [String]
    let urlIndex: Int
}

private struct SnakeCaseHandoffExport: Decodable {
    let task_id: String?
    let supports_background_handoff: Bool?
    let reason: String?
    let streams: [SnakeCaseStreamPlan]?

    func toDomain() -> HandoffExportPayload {
        HandoffExportPayload(
            taskID: task_id ?? "",
            supportsBackgroundHandoff: supports_background_handoff ?? false,
            reason: reason,
            streams: (streams ?? []).map { $0.toDomain() }
        )
    }
}

private struct SnakeCaseStreamPlan: Decodable {
    let stream_index: Int?
    let url_candidates: [String]?
    let headers: [String: String]?
    let part_file_path: String?
    let state_file_path: String?
    let total_bytes: Int64?
    let max_chunk_bytes: Int64?
    let remaining_ranges: [SnakeCaseChunkRange]?

    func toDomain() -> HandoffStreamPlan {
        let idx = stream_index ?? 0
        return HandoffStreamPlan(
            streamIndex: idx,
            urlCandidates: url_candidates ?? [],
            headers: headers ?? [:],
            partFilePath: part_file_path ?? "",
            stateFilePath: state_file_path ?? "",
            totalBytes: total_bytes ?? 0,
            maxChunkBytes: max_chunk_bytes ?? LiveBackgroundTransfer.maxDefaultChunkBytes,
            remainingRanges: (remaining_ranges ?? []).map {
                BackgroundChunkRange(
                    streamIndex: $0.stream_index ?? idx,
                    startOffset: $0.start_offset ?? $0.start ?? 0,
                    endOffset: $0.end_offset ?? $0.end ?? 0
                )
            }
        )
    }
}

private struct SnakeCaseChunkRange: Decodable {
    let stream_index: Int?
    let start_offset: Int64?
    let end_offset: Int64?
    let start: Int64?
    let end: Int64?
}
