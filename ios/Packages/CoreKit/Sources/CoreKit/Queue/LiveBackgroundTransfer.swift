import Foundation
#if canImport(BackgroundTasks) && os(iOS)
import BackgroundTasks
#endif
#if canImport(UIKit) && os(iOS)
import UIKit
#endif

/// Three-tier background download transfer manager (PLAN.md §8 / §15.2):
/// - Tier 1 (iOS 26+): `BGContinuedProcessingTaskRequest` (`.queue`), updates `task.progress`, escalates to Tier 2 on expiration.
/// - Tier 2: `handoff_export` -> 16-64 MB parts (or stream `maxChunkBytes`) -> up to 100 background
///   `URLSessionDownloadTask`s at once -> sync move to `work/<id>/bg/` -> immediate streaming write back into
///   `.part` + delete `.bin` -> `reconcilePendingChunks` batches `handoff_import` to update `.part.vdstate`.
/// - Tier 3: `UIApplication.beginBackgroundTask` fallback pause + local notification ("回到 App 继续下载").
public final class LiveBackgroundTransfer: BackgroundTransfer, @unchecked Sendable {
    public static var defaultSessionIdentifier: String { makeSessionIdentifier(bundleIdentifier: Bundle.main.bundleIdentifier) }
    public static var defaultContinuedIdentifierPrefix: String { makeContinuedIdentifierPrefix(bundleIdentifier: Bundle.main.bundleIdentifier) }
    /// Parts the system gets at once for one task. It wakes a suspended app only when it has nothing left to do, and
    /// later each time, so nearly everything has to be asked for up front. How many run at a time is up to the system.
    /// Apple's engineers call thousands bad and put the limit in the low hundreds.
    public static let defaultMaxConcurrentTasks: Int = 100
    public static let maxDefaultChunkBytes: Int64 = BackgroundChunkSlicer.defaultMacroChunkBytes

    internal static func makeSessionIdentifier(bundleIdentifier: String?) -> String {
        "\(normalizedBundleIdentifier(bundleIdentifier)).bgtransfer"
    }

    internal static func makeContinuedIdentifierPrefix(bundleIdentifier: String?) -> String {
        "\(normalizedBundleIdentifier(bundleIdentifier)).download"
    }

    private static func normalizedBundleIdentifier(_ bundleIdentifier: String?) -> String {
        let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "io.github.klaragraff.linkdownloader" : trimmed
    }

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
    private let maxConcurrentTasks: Int
    private let customSessionConfiguration: URLSessionConfiguration?
    private let customContinuedTaskRegistrar: ContinuedTaskRegistrar?
    private let customContinuedTaskSubmitter: ContinuedTaskSubmitter?
    private let chunkWriter = BackgroundChunkStreamWriter()
    private let pumpGate = TaskSerialGate()
    private let reconcileGate = TaskSerialGate()
    private let handoffGate = TaskSerialGate()

    private let stateLock = NSLock()
    // The session can already be attached when UIKit registers the wake.
    // Pair events and handlers FIFO in either order under stateLock.
    private var registrations: [SessionCompletion] = []
    private var earlyFinishes: [SessionCompletion] = []
    private var didCompleteWake = false
    private var continuedTaskTitles: [String: String] = [:]
    private var taskIDByContinuedIdentifier: [String: String] = [:]
    private var customRegisteredContinuedIdentifiers: Set<String> = []
    private var handoffPlansByTaskID: [String: BackgroundHandoffPlan] = [:]
    private var reclaimingTaskIDs: Set<String> = []
    private var discardingTaskIDs: Set<String> = []
    /// Per task, the trip to the background that counts: a newer one replaces it, also for a handoff under way.
    private var latestTrips: [String: (id: UUID, isExpired: @Sendable () -> Bool)] = [:]
    #if canImport(BackgroundTasks) && os(iOS)
    private var activeContinuedTasks: [String: AnyObject] = [:] // holds BGContinuedProcessingTask on iOS 26+
    #endif
    private var externalContinuedExpirationHandlers: [String: @Sendable (String) async -> Void] = [:]
    private var onTier3PauseTask: (@Sendable (String) async -> Void)?
    private var canReclaimToForeground: (@Sendable (String) async -> Bool)?
    typealias HandoffSelection = (key: String, index: Int, workDirectory: String)
    private var selectionProvider: (@Sendable (String) async -> HandoffSelection?)?

    func setHandoffSelectionProvider(_ provider: @escaping @Sendable (String) async -> HandoffSelection?) {
        stateLock.withLock { selectionProvider = provider }
    }

    private var onSuspendForHandoff: (@Sendable (String) async -> Bool)?
    private var isHandoffWanted: (@Sendable (String) async -> Bool)?
    private var onHandoffDropped: (@Sendable (String) async -> Void)?
    private var onHandoffRefused: (@Sendable (String) async -> Void)?

    /// Asked again right before the system download starts: the user may have stopped the task meanwhile.
    func setHandoffCheck(_ check: @escaping @Sendable (String) async -> Bool) {
        stateLock.withLock { isHandoffWanted = check }
    }

    /// Called when a suspended task gets no system download, so the queue can take it back.
    func setHandoffDroppedHandler(_ handler: @escaping @Sendable (String) async -> Void) {
        stateLock.withLock { onHandoffDropped = handler }
    }

    /// Called instead of the pause handler when the queue did not give away a task whose continued processing expired.
    func setRefusalHandler(_ handler: @escaping @Sendable (String) async -> Void) {
        stateLock.withLock { onHandoffRefused = handler }
    }

    /// Tasks the system goes on with while the app is open. No system event tells when such a download is over.
    private var followedTaskIDs: Set<String> = []
    /// Paused downloads that only the system can go on with. Their session tasks are suspended, not cancelled.
    private var heldTaskIDs: Set<String> = []
    private var mayFollow = true // not while the app is in the background
    /// The app was opened while the system had parts under way. Those are finished before the foreground takes over,
    /// because a part that is stopped halfway is lost. Nothing new starts meanwhile.
    private var finishingParts: [String: UUID] = [:]
    /// The counts of a resumed app may lag behind, so look only after `settle`. Give up after `stall` without a byte.
    var partTiming: (settle: Duration, tick: Duration, stall: Duration) = (.seconds(1), .milliseconds(500), .seconds(10))
    var availableDiskSpace: LiveDownloadQueue.AvailableDiskSpaceProvider = { LiveDownloadQueue.defaultAvailableDiskSpace(at: $0) }
    private var onFollowedDownloadEnded: (@Sendable (String) async -> Void)?

    func setFollowedDownloadEndHandler(_ handler: @escaping @Sendable (String) async -> Void) {
        stateLock.withLock { onFollowedDownloadEnded = handler }
    }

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
        continuedTaskSubmitter: ContinuedTaskSubmitter? = nil,
        maxConcurrentTasks: Int = LiveBackgroundTransfer.defaultMaxConcurrentTasks
    ) {
        self.store = store
        self.pythonRuntime = pythonRuntime
        self.progressStore = progressStore
        self.netGuard = netGuard
        self.notifier = notifier
        self.paths = paths
        self.sessionIdentifier = sessionIdentifier
        self.continuedIdentifierPrefix = continuedIdentifierPrefix
        self.maxConcurrentTasks = max(1, maxConcurrentTasks)
        self.customSessionConfiguration = sessionConfiguration
        self.customContinuedTaskRegistrar = continuedTaskRegistrar
        self.customContinuedTaskSubmitter = continuedTaskSubmitter

        let queue = OperationQueue()
        queue.name = "\(sessionIdentifier).delegate"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        self.delegateQueue = queue
    }

    deinit {
        session?.invalidateAndCancel()
    }

    /// Optional hook wired by `LiveDownloadQueue` so Tier 1 expiration -> Tier 3 fallback can pause tasks cleanly.
    /// Not public: a handler set by the app would replace the queue's, which waits for the stop to be saved.
    func setTier3PauseHandler(_ handler: @escaping @Sendable (String) async -> Void) {
        stateLock.lock()
        onTier3PauseTask = handler
        stateLock.unlock()
    }

    /// Registers a prefix-scoped Tier 1 (`BGContinuedProcessingTask`) expiration handler for non-Python engines
    /// (e.g. `"pan:"` for Go Pan downloads) so expiration runs their own pause/notification path without invoking Python.
    public func setExternalContinuedExpirationHandler(
        prefix: String,
        _ handler: @escaping @Sendable (String) async -> Void
    ) {
        guard !prefix.isEmpty else { return }
        stateLock.lock()
        externalContinuedExpirationHandlers[prefix] = handler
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
        let identifier = continuedIdentifier(for: taskID)
        stateLock.withLock {
            continuedTaskTitles[taskID] = title
            taskIDByContinuedIdentifier[identifier] = taskID
        }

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
        let identifier = continuedIdentifier(for: taskID)
        #if canImport(BackgroundTasks) && os(iOS)
        if #available(iOS 26.0, *) {
            let task: BGContinuedProcessingTask? = stateLock.withLock {
                let removed = activeContinuedTasks.removeValue(forKey: taskID) as? BGContinuedProcessingTask
                continuedTaskTitles.removeValue(forKey: taskID)
                taskIDByContinuedIdentifier.removeValue(forKey: identifier)
                return removed
            }
            if let task {
                task.setTaskCompleted(success: success)
            } else {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            }
        } else {
            stateLock.withLock {
                continuedTaskTitles.removeValue(forKey: taskID)
                taskIDByContinuedIdentifier.removeValue(forKey: identifier)
            }
        }
        #else
        stateLock.withLock {
            continuedTaskTitles.removeValue(forKey: taskID)
            taskIDByContinuedIdentifier.removeValue(forKey: identifier)
        }
        #endif
    }

    #if canImport(BackgroundTasks) && os(iOS)
    @available(iOS 26.0, *)
    private func attachContinuedTask(_ task: BGContinuedProcessingTask) {
        let taskID = resolveTaskID(forContinuedIdentifier: task.identifier)

        stateLock.lock()
        activeContinuedTasks[taskID] = task
        stateLock.unlock()

        task.expirationHandler = { [weak self] in
            guard let self else {
                task.setTaskCompleted(success: false)
                return
            }
            Task.detached(priority: .utility) {
                await self.handleContinuedTaskExpiration(taskID: taskID)
                task.setTaskCompleted(success: false)
            }
        }
    }
    #endif

    internal func handleContinuedTaskExpiration(taskID: String) async {
        let identifier = continuedIdentifier(for: taskID)
        let (externalHandler, pauseHandler): ((@Sendable (String) async -> Void)?, (@Sendable (String) async -> Void)?) = stateLock.withLock {
            #if canImport(BackgroundTasks) && os(iOS)
            activeContinuedTasks.removeValue(forKey: taskID)
            #endif
            continuedTaskTitles.removeValue(forKey: taskID)
            taskIDByContinuedIdentifier.removeValue(forKey: identifier)
            let matchedExternal = externalContinuedExpirationHandlers
                .filter { taskID.hasPrefix($0.key) }
                .max { $0.key.count < $1.key.count }?
                .value
            return (matchedExternal, onTier3PauseTask)
        }

        if let externalHandler {
            await externalHandler(taskID)
            return
        }

        // Escalate from Tier 1 -> Tier 2 (URLSession background chunks).
        switch (try? await prepareHandoffDetailed(taskID: taskID)) ?? .unsupported {
        case .handedOff:
            break
        case .unsupported:
            // Tier 2 cannot handle this stream (e.g. HLS/DASH): escalate to Tier 3.
            await pauseHandler?(taskID)
            await notifier.notifyBackgroundPaused(pausedCount: 1)
        case .dropped:
            // Post-processing stages (`.merging`/`.converting`/`.burning`) are ineligible for
            // Tier 2 URLSession handoff; gracefully pause on Tier 1 expiration to preserve `work/`.
            // Non-pausable stages (`.saving`/`.finishing`) safely ignore `pause`.
            await (stateLock.withLock { onHandoffRefused } ?? pauseHandler)?(taskID)
        }
    }

    internal func resolveTaskID(forContinuedIdentifier identifier: String) -> String {
        stateLock.withLock {
            if let mapped = taskIDByContinuedIdentifier[identifier] {
                return mapped
            }
            let prefixWithDot = "\(continuedIdentifierPrefix)."
            if identifier.hasPrefix(prefixWithDot) {
                return String(identifier.dropFirst(prefixWithDot.count))
            }
            return identifier
        }
    }

    public func isContinuedProcessingActive(for taskID: String) async -> Bool {
        #if canImport(BackgroundTasks) && os(iOS)
        return stateLock.withLock { activeContinuedTasks[taskID] != nil }
        #else
        return false
        #endif
    }

    internal func continuedIdentifier(for taskID: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let sanitized = taskID.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return "\(continuedIdentifierPrefix).\(String(sanitized))"
    }

    // MARK: - Tier 2: URLSession Background Handoff

    /// Splits arbitrary `[startOffset, endOffset)` ranges via `BackgroundChunkSlicer` (64 MB default macro-chunks).
    public static func sliceRanges(
        _ ranges: [BackgroundChunkRange],
        maxChunkBytes: Int64 = BackgroundChunkSlicer.defaultMacroChunkBytes
    ) -> [BackgroundChunkRange] {
        BackgroundChunkSlicer.sliceRanges(ranges, maxChunkBytes: maxChunkBytes)
    }

    public func prepareHandoff(taskID: String) async throws -> [BackgroundChunkRange] {
        guard case let .handedOff(ranges) = try await prepareHandoffDetailed(taskID: taskID) else { return [] }
        return ranges
    }

    private enum HandoffOutcome {
        case handedOff([BackgroundChunkRange])
        /// This download has no system download, so the caller pauses it.
        case unsupported
        /// The queue did not give the task away, the user stopped it or came back meanwhile, or it is handed over
        /// already. The caller must leave it alone.
        case dropped
    }

    /// One handoff per task at a time. A newer trip to the background takes over the one under way.
    /// `isExpired` is `nil` when a continued-processing task expires, which is not a trip of its own.
    private func prepareHandoffDetailed(
        taskID: String,
        isExpired: (@Sendable () -> Bool)? = nil
    ) async throws -> HandoffOutcome {
        let trip = UUID()
        if let isExpired { stateLock.withLock { latestTrips[taskID] = (trip, isExpired) } }
        defer { stateLock.withLock { if latestTrips[taskID]?.id == trip { latestTrips.removeValue(forKey: taskID) } } }
        let isLatestExpired: @Sendable () -> Bool = { [weak self] in
            guard let self else { return true }
            return self.stateLock.withLock { self.latestTrips[taskID] }?.isExpired() ?? false
        }
        return try await handoffGate.withLock(for: taskID) {
            guard !isReclaiming(taskID), !isLatestExpired() else { return .dropped }

            // 1. Suspend the queue worker for background handoff BEFORE cancelling Python so the queue
            //    never misclassifies the interruption as a user cancellation or deletes `work/<taskID>/`.
            let (suspend, check) = stateLock.withLock { (onSuspendForHandoff, isHandoffWanted) }
            if let suspend, !(await suspend(taskID)) {
                // While this one waited, an earlier handoff may have started the system download, or found that
                // there is none and left the pause to this newer trip.
                guard await check?(taskID) == true else { return .dropped }
                let chunks = try? await store.fetchChunks(taskID: taskID, states: nil)
                return chunks?.isEmpty == true ? .unsupported : .dropped
            }

            let result: Result<HandoffOutcome, any Error>
            do {
                result = .success(try await startHandoff(taskID: taskID, isExpired: isLatestExpired))
            } catch {
                result = .failure(error)
            }
            if case .success(.handedOff) = result { return try result.get() }
            // Nothing was started. If the task is no longer ours, what we found out about it is out of date.
            var isDropped = isReclaiming(taskID) || isLatestExpired()
            if !isDropped, let check { isDropped = !(await check(taskID)) }
            if case .success(.dropped) = result { isDropped = true }
            guard isDropped else { return try result.get() }
            await stateLock.withLock { onHandoffDropped }?(taskID)
            return .dropped
        }
    }

    private func startHandoff(taskID: String, isExpired: @Sendable () -> Bool) async throws -> HandoffOutcome {
        guard !isReclaiming(taskID), !isExpired() else { return .dropped }

        // 2. Signal Python to stop writing to `.part` / `.vdstate`. The queue has done that already, and a second
        //    signal could arrive late and stop the next worker.
        if stateLock.withLock({ isHandoffWanted == nil }) { await pythonRuntime.cancelTask(taskID: taskID) }
        guard !isReclaiming(taskID), !isExpired() else {
            return .dropped
        }

        // Cancel any stray in-flight session tasks for this taskID and reconcile already-completed chunks
        // before exporting fresh ranges from `.part.vdstate`.
        _ = await cancelSessionTasks(forTaskID: taskID)
        _ = try? await reconcilePendingChunks(forTaskID: taskID)
        guard !isReclaiming(taskID), !isExpired() else {
            return .dropped
        }

        // 3. Export remaining direct-URL stream plans from Python `ios_bridge.handoff_export`.
        // The worker has exited and Python no longer owns the selection.
        let provider = stateLock.withLock { selectionProvider }
        var arguments: [String: Any] = ["task_id": taskID]
        if let provider {
            guard let selection = await provider(taskID) else { return .unsupported }
            arguments["key"] = selection.key
            arguments["index"] = selection.index
            arguments["work_dir"] = selection.workDirectory
        }
        let argsJSON = try BridgeJSONCodec.encodeObject(arguments)
        let raw = try await pythonRuntime.call(function: PythonBridgeFunction.handoffExport, argsJSON: argsJSON)
        let payload = try Self.decodeHandoffExport(from: raw)
        guard payload.supportsBackgroundHandoff, !payload.streams.isEmpty else {
            return .unsupported
        }
        guard !isReclaiming(taskID), !isExpired() else {
            return .dropped
        }

        // 4. Slice remaining ranges (size from `partBytes`, or stream `maxChunkBytes`), build sidecar plan,
        //    and atomically replace `bg_chunks` in a single SQLite write transaction.
        var chunkRecordsToInsert: [BackgroundChunkRecord] = []
        var allRanges: [BackgroundChunkRange] = []
        var streamMetas: [BackgroundHandoffStreamMeta] = []
        var totalPlanBytes: Int64 = 0
        var totalRemainingBytes: Int64 = 0

        let partBytes = BackgroundChunkSlicer.partBytes(forRemaining: payload.streams.reduce(0) { sum, stream in
            sum + stream.remainingRanges.reduce(0) { $0 + ($1.isWholeFile ? 0 : max(0, $1.length)) }
        })
        for stream in payload.streams {
            // A missing URL must not turn an outstanding stream into pre-handoff bytes.
            guard stream.remainingRanges.isEmpty || !stream.urlCandidates.isEmpty else { return .unsupported }
            let sliced = Self.sliceRanges(stream.remainingRanges, maxChunkBytes: stream.maxChunkBytes > 0 ? stream.maxChunkBytes : partBytes)
            let isWholeFileStream = sliced.contains { $0.isWholeFile }
            if !isWholeFileStream && !sliced.isEmpty {
                guard stream.totalBytes > 0, sliced.allSatisfy({
                    $0.startOffset >= 0 && $0.endOffset <= stream.totalBytes
                }) else { return .unsupported }
            }
            let streamRemainingBytes = isWholeFileStream
                ? max(0, stream.totalBytes)
                : sliced.reduce(Int64(0)) { partial, range in partial + range.length }
            let streamTotalBytes = max(stream.totalBytes, streamRemainingBytes)
            let streamPreHandoffBytes = isWholeFileStream ? 0 : max(0, streamTotalBytes - streamRemainingBytes)
            totalPlanBytes += streamTotalBytes
            totalRemainingBytes += streamRemainingBytes

            guard !sliced.isEmpty else { continue }

            streamMetas.append(BackgroundHandoffStreamMeta(
                streamIndex: stream.streamIndex,
                urlCandidates: stream.urlCandidates,
                headers: stream.headers,
                partFilePath: stream.partFilePath,
                stateFilePath: stream.stateFilePath,
                totalBytes: stream.totalBytes,
                approximateSize: stream.approximateSize,
                preHandoffDownloadedBytes: streamPreHandoffBytes
            ))

            for range in sliced {
                allRanges.append(range)
                chunkRecordsToInsert.append(BackgroundChunkRecord(
                    id: 0,
                    taskID: taskID,
                    streamIndex: stream.streamIndex,
                    partFilePath: stream.partFilePath,
                    startOffset: range.startOffset,
                    endOffset: range.endOffset,
                    state: .pending
                ))
            }
        }

        guard !chunkRecordsToInsert.isEmpty else { return .unsupported }

        let preHandoffDownloadedBytes = max(0, totalPlanBytes - totalRemainingBytes)
        let plan = BackgroundHandoffPlan(
            taskID: taskID,
            totalBytes: totalPlanBytes,
            preHandoffDownloadedBytes: preHandoffDownloadedBytes,
            streams: streamMetas,
            finish: payload.finish
        )
        // `cancelAndReclaim` waits for this lock, so a stop either shows up in the check or cleans up what follows.
        let (records, ranges) = (chunkRecordsToInsert, allRanges)
        return try await pumpGate.withLock(for: taskID) {
            let check = stateLock.withLock { isHandoffWanted }
            let wanted = await check?(taskID) ?? true
            guard wanted, !isReclaiming(taskID), !isExpired() else { return .dropped }

            try BackgroundHandoffPlanStore.save(plan, paths: paths)
            stateLock.withLock { handoffPlansByTaskID[taskID] = plan }
            let insertedChunks = try await store.replaceChunks(taskID: taskID, with: records)

            // 5. Submit up to `maxConcurrentTasks` slices in a single batched `markChunksDownloading` transaction.
            _ = try await pumpPendingChunksLocked(
                forTaskID: taskID,
                initialPendingChunks: insertedChunks,
                fallbackMeta: nil
            )
            return .handedOff(ranges)
        }
    }

    /// Pumps `.pending` chunks into `URLSession` up to `maxConcurrentTasks` slices per task.
    /// Cold-wake safe: recovers stream URLs & headers from `handoff_plan.json` (or `fallbackMeta`).
    @discardableResult
    internal func pumpPendingChunks(
        forTaskID taskID: String,
        initialPendingChunks: [BackgroundChunkRecord]? = nil,
        fallbackMeta: ChunkTaskMetadata? = nil
    ) async throws -> Int {
        try await pumpGate.withLock(for: taskID) {
            try await pumpPendingChunksLocked(
                forTaskID: taskID,
                initialPendingChunks: initialPendingChunks,
                fallbackMeta: fallbackMeta
            )
        }
    }

    @discardableResult
    private func pumpPendingChunksLocked(
        forTaskID taskID: String,
        initialPendingChunks: [BackgroundChunkRecord]?,
        fallbackMeta: ChunkTaskMetadata?
    ) async throws -> Int {
        guard !isReclaiming(taskID), !isHeld(taskID), !isFinishingStartedParts(taskID) else { return 0 }

        let slots: Int
        var bytesAhead: Int64 = 0
        let pendingRows: [BackgroundChunkRecord]
        if let initialPendingChunks {
            slots = maxConcurrentTasks
            pendingRows = initialPendingChunks
        } else {
            let activeRows = try await store.fetchChunks(taskID: taskID, states: [.pending, .downloading])
            let inFlightCount = activeRows.reduce(0) { $0 + ($1.state == .downloading ? 1 : 0) }
            slots = max(0, maxConcurrentTasks - inFlightCount)
            guard slots > 0 else { return 0 }
            bytesAhead = activeRows.reduce(0) { $0 + ($1.state == .downloading ? max(0, $1.endOffset - $1.startOffset) : 0) }
            pendingRows = activeRows.filter { $0.state == .pending }
        }

        guard slots > 0, !pendingRows.isEmpty else { return 0 }

        let plan = loadOrCacheHandoffPlan(forTaskID: taskID)
        let streamsByIndex = Dictionary(uniqueKeysWithValues: (plan?.streams ?? []).map { ($0.streamIndex, $0) })
        let allowsCellular = await netGuard.allowsCellularAccess
        let urlSession = getOrCreateURLSession()
        // Finished parts wait on disk until the app runs. They must leave room to copy a part into the file, or none
        // of them can be used. With too little room only a few are asked for.
        let room = availableDiskSpace(paths.workDirectory(forTaskID: taskID)).map { $0 - 512 * 1024 * 1024 }
        let inFlight = maxConcurrentTasks - slots

        var updates: [(chunkID: Int64, sessionTaskIdentifier: Int)] = []
        var tasksToResume: [URLSessionDownloadTask] = []

        for chunk in pendingRows where tasksToResume.count < slots {
            let bytes = max(0, chunk.endOffset - chunk.startOffset)
            if let room, bytesAhead + bytes > room, inFlight + tasksToResume.count >= 4 { break }
            let candidates: [String]
            let expectedTotal: Int64?
            let headers: [String: String]
            if let stream = streamsByIndex[chunk.streamIndex], !stream.urlCandidates.isEmpty {
                expectedTotal = chunk.isWholeFile && stream.approximateSize == true ? nil : stream.totalBytes
                candidates = stream.urlCandidates
                headers = stream.headers
            } else if let fallbackMeta, fallbackMeta.streamIndex == chunk.streamIndex, !fallbackMeta.urlCandidates.isEmpty {
                expectedTotal = fallbackMeta.expectedTotal
                candidates = fallbackMeta.urlCandidates
                headers = fallbackMeta.headers
            } else {
                continue
            }
            guard !Self.carriesLogin(headers), let firstURL = candidates.first.flatMap(URL.init(string:)) else { continue }

            let downloadTask = createDownloadTask(
                in: urlSession,
                url: firstURL,
                headers: headers,
                chunk: chunk,
                expectedTotal: expectedTotal,
                urlCandidates: candidates,
                urlIndex: 0,
                allowsCellular: allowsCellular
            )
            updates.append((chunkID: chunk.id, sessionTaskIdentifier: downloadTask.taskIdentifier))
            tasksToResume.append(downloadTask)
            bytesAhead += bytes
        }

        guard !updates.isEmpty else { return 0 }
        if isReclaiming(taskID) {
            tasksToResume.forEach { $0.cancel() }
            return 0
        }

        do {
            try await store.markChunksDownloading(updates)
        } catch {
            tasksToResume.forEach { $0.cancel() }
            throw error
        }
        tasksToResume.forEach { $0.resume() }
        return tasksToResume.count
    }

    /// Keeps the rows and the plan: without a selection they are all the system can go on with.
    public func holdSystemDownload(taskID: String) async {
        stateLock.withLock {
            heldTaskIDs.insert(taskID)
            followedTaskIDs.remove(taskID)
            finishingParts.removeValue(forKey: taskID)
        }
        await pumpGate.withLock(for: taskID) {
            for task in await getOrCreateURLSession().allTasks
            where isHeld(taskID) && task.state == .running && Self.taskID(from: task) == taskID {
                task.suspend()
            }
        }
    }

    public func continueSystemDownload(taskID: String) async -> Bool {
        _ = stateLock.withLock { heldTaskIDs.remove(taskID) }
        return await followSystemDownload(taskID: taskID)
    }

    private func followSystemDownload(taskID: String) async -> Bool {
        // A new session first hands over what ended while the app was closed.
        _ = await getOrCreateURLSession().allTasks
        for delay in [100, 200, 400, 800, 0] {
            await drainDelegateQueue()
            await waitForPendingDelegateWrites() // before the lock, because those writes need it too
            let goesOn = await pumpGate.withLock(for: taskID) {
                // Before reading anything, so that a part that ends from now on is noticed.
                stateLock.withLock { if mayFollow { _ = followedTaskIDs.insert(taskID) } }
                return await hasLiveSystemDownload(taskID)
            }
            if goesOn == true { return true }
            if goesOn == false { break }
            try? await Task.sleep(for: .milliseconds(delay))
        }
        _ = stateLock.withLock { followedTaskIDs.remove(taskID) }
        return false
    }

    /// Every missing part must be under way or able to start. A row alone proves nothing: iOS drops the downloads of
    /// an app that the user closed in the app switcher. Nil when a part is over but its row does not say so (yet).
    private func hasLiveSystemDownload(_ taskID: String) async -> Bool? {
        guard !isReclaiming(taskID), loadOrCacheHandoffPlan(forTaskID: taskID) != nil else { return false }
        let allowsCellular = await netGuard.allowsCellularAccess
        var live: Set<Int64> = []
        for task in await getOrCreateURLSession().allTasks where task.state == .running || task.state == .suspended {
            guard let meta = Self.metadata(of: task), meta.taskID == taskID else { continue }
            live.insert(meta.chunkID)
            guard task.state == .suspended, !isHeld(taskID) else { continue }
            await goOn(task, meta, allowsCellular: allowsCellular)
        }
        guard let rows = try? await store.fetchChunks(taskID: taskID, states: nil) else { return nil }
        guard !rows.contains(where: { $0.state == .failed }) else { return false }
        let missing = rows.filter { $0.state == .downloading }
        guard missing.allSatisfy({ live.contains($0.id) }) else { return nil }
        guard rows.contains(where: { $0.state == .pending }) else { return !missing.isEmpty }
        let started = (try? await pumpPendingChunksLocked(forTaskID: taskID, initialPendingChunks: nil, fallbackMeta: nil)) ?? 0
        return started > 0 || !missing.isEmpty
    }

    /// The setting for mobile data may have changed since the part was asked for, maybe before a restart, and a request
    /// cannot be changed: ask for the part again.
    private func goOn(_ task: URLSessionTask, _ meta: ChunkTaskMetadata, allowsCellular: Bool) async {
        if let old = task.originalRequest?.allowsCellularAccess, old != allowsCellular,
           await requestPart(meta, urlIndex: meta.urlIndex) {
            task.cancel()
        } else if task.state == .suspended {
            task.resume()
        }
    }

    /// After each part of a followed download: tells the queue when the system has nothing left to do for it.
    private func checkFollowedDownload(_ taskID: String) {
        guard stateLock.withLock({ followedTaskIDs.contains(taskID) }) else { return }
        // Separate, because this waits for the delegate writes, and one of them may be the caller.
        Task.detached(priority: .utility) { [weak self] in await self?.finishSystemDownloadIfOver(taskID: taskID) }
    }

    public func finishSystemDownloadIfOver(taskID: String) async {
        guard stateLock.withLock({ mayFollow }), await !followSystemDownload(taskID: taskID),
              let handler = stateLock.withLock({ mayFollow ? onFollowedDownloadEnded : nil }) else { return }
        await handler(taskID)
    }

    public func cancelAndReclaim(taskID: String, flushCompleted: Bool) async -> Bool {
        let wasFinishing = stateLock.withLock {
            followedTaskIDs.remove(taskID)
            heldTaskIDs.remove(taskID)
            reclaimingTaskIDs.insert(taskID)
            if !flushCompleted { discardingTaskIDs.insert(taskID) }
            return finishingParts.removeValue(forKey: taskID) != nil
        }
        defer {
            stateLock.withLock {
                reclaimingTaskIDs.remove(taskID)
                discardingTaskIDs.remove(taskID)
            }
        }

        // Wait for any in-flight pump to finish before cancelling session tasks.
        await pumpGate.withLock(for: taskID) {}

        let chunksBefore = (try? await store.fetchChunks(taskID: taskID, states: nil)) ?? []
        // A replaced database has no chunk rows, but iOS may still be downloading: the saved plan shows that.
        let hadDiskPlan = FileManager.default.fileExists(
            atPath: BackgroundHandoffPlanStore.planURL(paths: paths, taskID: taskID).path
        )
        let cancelledCount = await cancelSessionTasks(
            forTaskID: taskID,
            reattachIfNeeded: hadDiskPlan || chunksBefore.contains { $0.state == .downloading }
        )

        await drainDelegateQueue()
        await waitForPendingDelegateWrites()

        let existingChunks = (try? await store.fetchChunks(taskID: taskID, states: nil)) ?? chunksBefore
        let hadCachedPlan = stateLock.withLock { handoffPlansByTaskID[taskID] != nil }
        let hadBackgroundState = cancelledCount > 0
            || existingChunks.contains { $0.state != .reconciled }
            || hadCachedPlan
            || hadDiskPlan

        if flushCompleted {
            _ = try? await reconcilePendingChunks(forTaskID: taskID)
            if wasFinishing { await reportCumulativeProgress(forTaskID: taskID) } // without the stopped parts
        }

        try? await store.deleteChunks(taskID: taskID)
        _ = stateLock.withLock { handoffPlansByTaskID.removeValue(forKey: taskID) }
        BackgroundHandoffPlanStore.remove(taskID: taskID, paths: paths)
        await removeBackgroundChunksDirectoryContents(forTaskID: taskID)
        return hadBackgroundState
    }

    /// Launch recovery and foreground activation share this destructive handoff.
    func setForegroundReclaimEligibility(_ handler: @escaping @Sendable (String) async -> Bool) {
        stateLock.withLock { canReclaimToForeground = handler }
    }

    public func reclaimAllToForeground() async -> [String] {
        stateLock.withLock { mayFollow = true }
        var candidateIDs: [String] = []
        var seen: Set<String> = []
        let storeIDs = (try? await store.fetchTaskIDsWithChunks(states: [.pending, .downloading, .completed])) ?? []
        for taskID in storeIDs + (await activeSessionTaskIDs()) where seen.insert(taskID).inserted {
            candidateIDs.append(taskID)
        }

        var reclaimed: [String] = []
        let eligible = stateLock.withLock { canReclaimToForeground }
        for taskID in candidateIDs {
            if let eligible, !(await eligible(taskID)) { continue }
            if await letStartedPartsFinish(taskID) { continue }
            if await cancelAndReclaim(taskID: taskID, flushCompleted: true) {
                reclaimed.append(taskID)
            }
        }
        return reclaimed
    }

    /// The queue leaves such a task alone: it gets the task back when the parts are done.
    func isFinishingStartedParts(_ taskID: String) -> Bool {
        stateLock.withLock { finishingParts[taskID] != nil }
    }

    private func letStartedPartsFinish(_ taskID: String) async -> Bool {
        let (check, giveBack) = stateLock.withLock { (isHandoffWanted, onHandoffDropped) }
        guard let check, let giveBack, await check(taskID), await !runningTasks(taskID).isEmpty else { return false }
        let id = UUID()
        let (isFinishing, isNew) = stateLock.withLock {
            guard finishingParts[taskID] == nil else { return (true, false) }
            guard mayFollow else { return (false, false) }
            finishingParts[taskID] = id
            return (true, true)
        }
        guard isNew else { return isFinishing }
        Task.detached(priority: .utility) { [weak self] in
            await self?.followStartedParts(taskID, id: id)
            guard let self, self.stateLock.withLock({
                guard self.mayFollow, self.finishingParts[taskID] == id else { return false }
                self.finishingParts.removeValue(forKey: taskID)
                return true
            }) else { return }
            await giveBack(taskID)
            // The user may have left just now, too late for the handoff of that trip to see this task.
            guard self.stateLock.withLock({ !self.mayFollow }) else { return }
            if case .unsupported = (try? await self.prepareHandoffDetailed(taskID: taskID)) ?? .unsupported {
                await self.stateLock.withLock { self.onTier3PauseTask }?(taskID)
            }
        }
        return true
    }

    private func followStartedParts(_ taskID: String, id: UUID) async {
        func isCurrent() -> Bool { stateLock.withLock { finishingParts[taskID] == id } }
        let timing = partTiming
        try? await Task.sleep(for: timing.settle)
        // Suspended, not cancelled: if the user leaves again, the system goes on with them.
        await pumpGate.withLock(for: taskID) {
            for task in await runningTasks(taskID) where task.countOfBytesReceived == 0 && isCurrent() { task.suspend() }
        }
        var (last, lastChange) = ((parts: -1, bytes: Int64(0)), ContinuousClock.now)
        var previous: (bytes: Int64, time: ContinuousClock.Instant)?
        while isCurrent() {
            var tasks = await runningTasks(taskID)
            if tasks.isEmpty {
                // A failed part may be asked for again from another address.
                await drainDelegateQueue()
                await waitForPendingDelegateWrites()
                tasks = await runningTasks(taskID)
                if tasks.isEmpty { return }
            }
            let now = (parts: tasks.count, bytes: tasks.reduce(Int64(0)) { $0 + max(0, $1.countOfBytesReceived) })
            if now != last { (last, lastChange) = (now, .now) }
            if lastChange.duration(to: .now) > timing.stall { return }
            await reportCumulativeProgress(forTaskID: taskID, receiving: now.bytes) { bytes in
                defer { previous = (bytes, .now) }
                guard let previous else { return 0 }
                let seconds = previous.time.duration(to: .now) / .seconds(1)
                return seconds > 0 ? Int64(max(0, Double(bytes - previous.bytes) / seconds)) : 0
            }
            try? await Task.sleep(for: timing.tick)
        }
    }

    /// The user left again: the system goes on with all parts of these tasks.
    private func goOnWithAllParts(_ taskIDs: [String]) async {
        for taskID in taskIDs {
            await pumpGate.withLock(for: taskID) {
                guard !isReclaiming(taskID), !isHeld(taskID), !isFinishingStartedParts(taskID) else { return }
                let allowsCellular = await netGuard.allowsCellularAccess
                for task in await getOrCreateURLSession().allTasks where task.state == .running || task.state == .suspended {
                    guard let meta = Self.metadata(of: task), meta.taskID == taskID else { continue }
                    await goOn(task, meta, allowsCellular: allowsCellular)
                }
                _ = try? await pumpPendingChunksLocked(forTaskID: taskID, initialPendingChunks: nil, fallbackMeta: nil)
            }
        }
    }

    private func runningTasks(_ taskID: String) async -> [URLSessionTask] {
        guard let session = stateLock.withLock({ session }) else { return [] }
        return await session.allTasks.filter { $0.state == .running && Self.taskID(from: $0) == taskID }
    }

    public func handleBackgroundSessionEvents(
        identifier: String,
        completionHandler: @escaping @Sendable () -> Void
    ) async {
        registerBackgroundSessionEvents(identifier: identifier, deadline: .now + .seconds(25),
                                        completionHandler: completionHandler)
    }

    /// Register synchronously from UIKit, before reattaching the session off the main thread.
    public func registerBackgroundSessionEvents(
        identifier: String, deadline: ContinuousClock.Instant,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        guard identifier == sessionIdentifier else {
            Task { @MainActor in completionHandler() }
            return
        }
        let completion = stateLock.withLock {
            if !earlyFinishes.isEmpty { return earlyFinishes.removeFirst() }
            let wake = SessionCompletion()
            registrations.append(wake)
            return wake
        }
        Task { @MainActor in completion.register(completionHandler) }
        armDeadline(deadline, for: completion)
        Task.detached(priority: .utility) { [self] in _ = getOrCreateURLSession() }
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

        let taskIDs = try await store.fetchTaskIDsWithChunks(states: [.completed])

        var totalReconciled = 0
        var readyTaskIDs: [String] = []
        for taskID in taskIDs {
            let result = try await reconcileTask(taskID)
            totalReconciled += result.count
            if result.ready { readyTaskIDs.append(taskID) }
        }
        return (totalReconciled, readyTaskIDs)
    }

    public func reconcilePendingChunks(forTaskID taskID: String) async throws -> Int {
        try await reconcileTask(taskID).count
    }

    /// One at a time for each task: while one call has renamed the file but not yet updated the chunk rows,
    /// a second one would find neither the part nor a finished download.
    private func reconcileTask(_ taskID: String) async throws -> (count: Int, ready: Bool) {
        try await reconcileGate.withLock(for: taskID) { try await reconcileTaskLocked(taskID) }
    }

    private func reconcileTaskLocked(_ taskID: String) async throws -> (count: Int, ready: Bool) {
        await waitForPendingDelegateWrites()

        let completedChunks = try await store.fetchChunks(taskID: taskID, states: [.completed])
        guard !completedChunks.isEmpty else { return (0, false) }

        var doneRanges: [HandoffDoneRange] = []
        var completedWholeFiles: [String] = []
        var seenWholeFiles: Set<String> = []
        var reconciledIDs: [Int64] = []
        doneRanges.reserveCapacity(completedChunks.count)
        reconciledIDs.reserveCapacity(completedChunks.count)

        for chunk in completedChunks {
            if chunk.isWholeFile {
                guard let finalPath = Self.ensureWholeFileReady(chunk: chunk) else { continue }
                if chunk.localFilePath != nil {
                    try? await store.markChunkFlushedToPart(chunkID: chunk.id)
                }
                if seenWholeFiles.insert(finalPath).inserted {
                    completedWholeFiles.append(finalPath)
                }
                reconciledIDs.append(chunk.id)
                continue
            }
            let flushed = (try? await chunkWriter.ensureFlushedToPart(chunk: chunk)) ?? false
            guard flushed else { continue }
            if chunk.localFilePath != nil {
                try? await store.markChunkFlushedToPart(chunkID: chunk.id)
            }
            doneRanges.append(HandoffDoneRange(
                partFilePath: chunk.partFilePath,
                startOffset: chunk.startOffset,
                endOffset: chunk.endOffset
            ))
            reconciledIDs.append(chunk.id)
        }

        guard !reconciledIDs.isEmpty else { return (0, false) }

        // Ensure embedded Python is initialized on cold background wakes before calling `handoff_import`.
        try? await pythonRuntime.start()

        // Notify Python `handoff_import` in one batch to atomically update `.part.vdstate` and account for whole files.
        let rangePayload: [[String: Any]] = doneRanges.map { range in
            [
                "part_file_path": range.partFilePath,
                "start_offset": range.startOffset,
                "end_offset": range.endOffset
            ]
        }
        var importPayload: [String: Any] = [
            "task_id": taskID,
            "done_ranges": rangePayload
        ]
        if !completedWholeFiles.isEmpty {
            importPayload["completed_whole_files"] = completedWholeFiles
        }
        let importArgs = try BridgeJSONCodec.encodeObject(importPayload)
        let importResp = try await pythonRuntime.call(function: PythonBridgeFunction.handoffImport, argsJSON: importArgs)
        let result = try BridgeJSONCodec.decodePayload(ImportResult.self, from: importResp)
        // Python can return ok for a skipped or partial .vdstate. Keep those rows
        // retryable. A completed sibling may already have been renamed to its final path.
        let completed = Set(result.completedFiles)
        guard result.updatedFiles >= completed.count, !completed.isEmpty else { return (0, false) }
        let offered = Set(reconciledIDs)
        let confirmed = completedChunks.filter {
            offered.contains($0.id) && completed.contains(Self.finalFilePath(forPartPath: $0.partFilePath))
        }.map(\.id)
        guard !confirmed.isEmpty else { return (0, false) }
        try await store.markChunksReconciled(chunkIDs: confirmed)

        let chunks = try await store.fetchChunks(taskID: taskID, states: nil)
        let ready = result.remainingBytes == 0 && Self.isReconciled(taskID: taskID, chunks: chunks, paths: paths)
        return (confirmed.count, ready)
    }

    private struct ImportResult: Decodable {
        let updatedFiles: Int
        let completedFiles: [String]
        let remainingBytes: Int64
    }

    static func isReconciled(taskID: String, chunks: [BackgroundChunkRecord], paths: StoragePaths) -> Bool {
        guard !chunks.isEmpty, chunks.allSatisfy({ $0.taskID == taskID && $0.state == .reconciled }) else {
            return false
        }
        // Keep the sidecar until reclaim so the queue can repeat this check
        // after suspension. A missing or unreadable plan proves nothing.
        guard let plan = BackgroundHandoffPlanStore.load(taskID: taskID, paths: paths),
              plan.taskID == taskID, plan.version == BackgroundHandoffPlan.currentVersion,
              plan.preHandoffDownloadedBytes >= 0, plan.totalBytes >= plan.preHandoffDownloadedBytes else {
            return false
        }
        let groups = Dictionary(grouping: chunks, by: \.streamIndex)
        guard groups.count == plan.streams.count else { return false }
        var remaining = plan.totalBytes - plan.preHandoffDownloadedBytes
        for stream in plan.streams {
            guard stream.preHandoffDownloadedBytes >= 0, stream.totalBytes >= stream.preHandoffDownloadedBytes,
                  let rows = groups[stream.streamIndex],
                  rows.allSatisfy({ $0.partFilePath == stream.partFilePath }) else { return false }
            let expected = stream.totalBytes - stream.preHandoffDownloadedBytes
            guard expected <= remaining else { return false }
            if rows.count == 1, rows[0].isWholeFile {
                // Whole-file totals can be estimates. Import verified the actual file.
                remaining -= expected
                continue
            }
            var bytes: Int64 = 0
            var end: Int64 = 0
            for row in rows.sorted(by: { $0.startOffset < $1.startOffset }) {
                guard row.startOffset >= end, row.endOffset > row.startOffset,
                      row.endOffset <= stream.totalBytes else { return false }
                bytes += row.endOffset - row.startOffset
                end = row.endOffset
            }
            guard bytes == expected else { return false }
            remaining -= bytes
        }
        return remaining == 0
    }

    // MARK: - Tier 3: `beginBackgroundTask` Fallback + Local Notification

    /// Called when the app transitions to background. Coordinates Tier 1 -> Tier 2 -> Tier 3 fallback.
    /// When `isExpired` is supplied (synchronously acquired by `AppDelegate` / `AppEnvironment`), no second
    /// `MainActor.run { beginBackgroundTask }` assertion is created.
    public func handleAppDidEnterBackground(
        activeTaskIDs: [String],
        isExpired: (@Sendable () -> Bool)? = nil,
        onPauseTask: @escaping @Sendable (String) async -> Void
    ) async {
        // From here on the system wakes the app when a download is over, and the app has little time then.
        if isExpired?() != true {
            let finishing = stateLock.withLock {
                mayFollow = false
                followedTaskIDs.removeAll()
                defer { finishingParts.removeAll() }
                return Array(finishingParts.keys)
            }
            await goOnWithAllParts(finishing)
        }
        guard !activeTaskIDs.isEmpty || stateLock.withLock({ !latestTrips.isEmpty }) else { return }

        let effectiveIsExpired: @Sendable () -> Bool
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

        let fallbackFlag: ExpirationFlag?
        if let isExpired {
            effectiveIsExpired = isExpired
            fallbackFlag = nil
        } else {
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
            effectiveIsExpired = { flag.isExpired }
            fallbackFlag = flag
        }

        defer {
            if let idToEnd = fallbackFlag?.takeTaskID(), idToEnd != .invalid {
                Task { @MainActor in
                    UIApplication.shared.endBackgroundTask(idToEnd)
                }
            }
        }
        #else
        effectiveIsExpired = isExpired ?? { false }
        #endif

        // A handoff left over from the last trip may be giving its task back right now. This trip needs it too.
        let leftOver = stateLock.withLock { Array(latestTrips.keys) }.filter { !activeTaskIDs.contains($0) }
        // All at once: every worker gets its stop signal now, so one that stops slowly does not hold up the others.
        let pausedCount = await withTaskGroup(of: Int.self) { group in
            for taskID in Set(activeTaskIDs + leftOver) {
                group.addTask { [self] in
                    if effectiveIsExpired() { return 0 }
                    if await isContinuedProcessingActive(for: taskID) || effectiveIsExpired() { return 0 }
                    let outcome = (try? await prepareHandoffDetailed(taskID: taskID, isExpired: effectiveIsExpired)) ?? .unsupported
                    guard !effectiveIsExpired(), case .unsupported = outcome else { return 0 }
                    await onPauseTask(taskID)
                    return 1
                }
            }
            return await group.reduce(0, +)
        }

        if pausedCount > 0 && !effectiveIsExpired() {
            await notifier.notifyBackgroundPaused(pausedCount: pausedCount)
        }
    }

    // MARK: - URLSession Management & Delegate Callbacks

    private func getOrCreateURLSession() -> URLSession {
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
        // Keep session-level cellular/expensive/constrained enabled so per-request `allowsCellularAccess`
        // can cleanly block cellular without blocking hotspot/Low-Data-Mode Wi-Fi or freezing policy changes.
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true

        let proxy = BackgroundSessionDelegateProxy(owner: self)
        let newSession = URLSession(configuration: config, delegate: proxy, delegateQueue: delegateQueue)
        self.delegateProxy = proxy
        self.session = newSession
        return newSession
    }

    /// Plans from older versions may hold a login cookie, which would go to every backup address and along redirects.
    /// Nothing new is asked for with such a plan: the download ends, and the app goes on with it or asks for a new parse.
    private static func carriesLogin(_ headers: [String: String]) -> Bool {
        headers.keys.contains { $0.lowercased() == "cookie" }
    }

    private func createDownloadTask(
        in urlSession: URLSession,
        url: URL,
        headers: [String: String],
        chunk: BackgroundChunkRecord,
        expectedTotal: Int64?,
        urlCandidates: [String],
        urlIndex: Int,
        allowsCellular: Bool
    ) -> URLSessionDownloadTask {
        var request = URLRequest(url: url)
        request.allowsCellularAccess = allowsCellular
        request.allowsExpensiveNetworkAccess = true
        request.allowsConstrainedNetworkAccess = true
        for (key, value) in headers {
            if key.lowercased() == "range" { continue }
            request.setValue(value, forHTTPHeaderField: key)
        }
        if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        if !chunk.isWholeFile {
            request.setValue("bytes=\(chunk.startOffset)-\(chunk.endOffset - 1)", forHTTPHeaderField: "Range")
        }

        let task = urlSession.downloadTask(with: request)
        let meta = ChunkTaskMetadata(
            chunkID: chunk.id,
            taskID: chunk.taskID,
            streamIndex: chunk.streamIndex,
            startOffset: chunk.startOffset,
            endOffset: chunk.endOffset,
            expectedTotal: expectedTotal,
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

        guard !isDiscarding(meta.taskID) else { return }

        let isWholeFile = meta.endOffset < 0
        guard meta.accepts(downloadTask.response) else {
            recordChunkFailureAsync(meta: meta)
            return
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

            if isWholeFile {
                let exact = meta.expectedTotal ?? 0
                guard actualBytes > 0, exact <= 0 || actualBytes == exact,
                      !Self.looksLikeErrorPage(at: destURL) else {
                    try? fm.removeItem(at: destURL)
                    recordChunkFailureAsync(meta: meta)
                    return
                }
                _ = try Self.moveWholeFileToFinal(from: destURL, partFilePath: meta.partFilePath)

                pendingDelegateWrites.enter()
                Task.detached(priority: .utility) { [weak self] in
                    defer { self?.pendingDelegateWrites.leave() }
                    guard let self, !self.isDiscarding(meta.taskID) else { return }
                    try? await self.store.markChunkFlushedToPart(chunkID: meta.chunkID)
                    await self.reportCumulativeProgress(forTaskID: meta.taskID)
                    _ = try? await self.pumpPendingChunks(forTaskID: meta.taskID, fallbackMeta: meta)
                    self.checkFollowedDownload(meta.taskID)
                }
                return
            }

            let expectedBytes = meta.endOffset - meta.startOffset
            guard expectedBytes > 0, actualBytes == expectedBytes else {
                try? fm.removeItem(at: destURL)
                recordChunkFailureAsync(meta: meta)
                return
            }

            pendingDelegateWrites.enter()
            Task.detached(priority: .utility) { [weak self] in
                defer { self?.pendingDelegateWrites.leave() }
                guard let self else { return }
                if self.isDiscarding(meta.taskID) {
                    try? FileManager.default.removeItem(at: destURL)
                    return
                }

                // 1. Record `.completed` with temp `.bin` path first (crash-safe checkpoint).
                try? await self.store.markChunkCompleted(chunkID: meta.chunkID, localFilePath: destURL.path)

                // 2. Immediately stream `.bin` into `.part` via fixed buffer, `synchronize()`, and delete `.bin`.
                do {
                    try await self.chunkWriter.writeChunkAndDeleteTemp(
                        localFileURL: destURL,
                        toPartPath: meta.partFilePath,
                        startOffset: meta.startOffset,
                        endOffset: meta.endOffset
                    )
                    try? await self.store.markChunkFlushedToPart(chunkID: meta.chunkID)
                } catch {
                    // Preserve `.bin` and `local_file` so `reconcilePendingChunks` can retry safely.
                }

                // 3. Report accurate cumulative progress using `BackgroundHandoffPlan`.
                await self.reportCumulativeProgress(forTaskID: meta.taskID)

                // 4. Refill the bounded sliding window with the next pending slice (skipped if reclaiming).
                _ = try? await self.pumpPendingChunks(forTaskID: meta.taskID, fallbackMeta: meta)
                self.checkFollowedDownload(meta.taskID)
            }
        } catch {
            recordChunkFailureAsync(meta: meta)
        }
    }

    fileprivate func handleTaskError(task: URLSessionTask, error: Error) {
        guard let meta = Self.metadata(of: task) else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            checkFollowedDownload(meta.taskID) // iOS may have dropped it
            return
        }
        recordChunkFailureAsync(meta: meta)
    }

    internal func handleBackgroundSessionFinished(identifier: String, timeout: Duration = .seconds(25)) {
        let deadline = ContinuousClock.now + timeout
        guard identifier == sessionIdentifier else { return }
        let completion: SessionCompletion? = stateLock.withLock {
            if !registrations.isEmpty {
                didCompleteWake = true
                return registrations.removeFirst()
            }
            // A finish delivered after the previous wake's deadline is stale. It
            // must not become an unscoped token that a later wake can consume.
            if didCompleteWake { return nil }
            let wake = SessionCompletion()
            earlyFinishes.append(wake)
            return wake
        }
        guard let completion else { return }
        armDeadline(deadline, for: completion)
        Task.detached(priority: .utility) { [self] in
            let (_, readyTaskIDs) = (try? await reconcilePendingChunksInternal()) ?? (0, [])
            if !readyTaskIDs.isEmpty {
                let handler = stateLock.withLock { onChunksReconciled }
                await handler?(readyTaskIDs, true)
            }
            await completion.finish()
        }
    }

    private func armDeadline(_ deadline: ContinuousClock.Instant, for completion: SessionCompletion) {
        Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            self?.stateLock.withLock {
                self?.didCompleteWake = true
                self?.registrations.removeAll { $0 === completion }
                self?.earlyFinishes.removeAll { $0 === completion }
            }
            completion.finish()
        }
    }

    @MainActor private final class SessionCompletion {
        private var handler: (@Sendable () -> Void)?
        private var finished = false
        nonisolated init() {}

        func register(_ callback: @escaping @Sendable () -> Void) {
            if finished { callback() }
            else { handler = callback }
        }

        func finish() {
            finished = true
            let callback = handler
            handler = nil
            callback?()
        }
    }

    private func recordChunkFailureAsync(meta: ChunkTaskMetadata) {
        guard !isDiscarding(meta.taskID) else { return }
        pendingDelegateWrites.enter()
        Task.detached(priority: .utility) { [weak self] in
            defer { self?.pendingDelegateWrites.leave() }
            guard let self else { return }
            await self.pumpGate.withLock(for: meta.taskID) {
                guard !self.isDiscarding(meta.taskID) else { return }
                try? await self.store.markChunkFailed(chunkID: meta.chunkID)
                guard !self.isReclaiming(meta.taskID) else { return }

                // Retry on the next candidate URL if available (keeping this slot bounded).
                let nextIndex = meta.urlIndex + 1
                if await self.requestPart(meta, urlIndex: nextIndex) { return }

                // Slot freed: pump next pending slice so remaining chunks do not stall.
                _ = try? await self.pumpPendingChunksLocked(
                    forTaskID: meta.taskID,
                    initialPendingChunks: nil,
                    fallbackMeta: meta
                )
            }
            self.checkFollowedDownload(meta.taskID)
        }
    }

    /// Asks for one part again. Call it with the pump lock held.
    private func requestPart(_ meta: ChunkTaskMetadata, urlIndex: Int) async -> Bool {
        guard !Self.carriesLogin(meta.headers), urlIndex < meta.urlCandidates.count,
              let url = URL(string: meta.urlCandidates[urlIndex]) else { return false }
        let allowsCellular = await netGuard.allowsCellularAccess
        let chunk = BackgroundChunkRecord(
            id: meta.chunkID,
            taskID: meta.taskID,
            streamIndex: meta.streamIndex,
            partFilePath: meta.partFilePath,
            startOffset: meta.startOffset,
            endOffset: meta.endOffset,
            state: .downloading
        )
        let task = createDownloadTask(
            in: getOrCreateURLSession(),
            url: url,
            headers: meta.headers,
            chunk: chunk,
            expectedTotal: meta.expectedTotal,
            urlCandidates: meta.urlCandidates,
            urlIndex: urlIndex,
            allowsCellular: allowsCellular
        )
        do {
            try await store.markChunksDownloading([(chunkID: meta.chunkID, sessionTaskIdentifier: task.taskIdentifier)])
        } catch {
            task.cancel()
            return false
        }
        if !isHeld(meta.taskID) { task.resume() }
        return true
    }

    private func isReclaiming(_ taskID: String) -> Bool {
        stateLock.withLock { reclaimingTaskIDs.contains(taskID) }
    }

    private func isHeld(_ taskID: String) -> Bool {
        stateLock.withLock { heldTaskIDs.contains(taskID) }
    }

    private func isDiscarding(_ taskID: String) -> Bool {
        stateLock.withLock { discardingTaskIDs.contains(taskID) }
    }

    private func loadOrCacheHandoffPlan(forTaskID taskID: String) -> BackgroundHandoffPlan? {
        if let cached = stateLock.withLock({ handoffPlansByTaskID[taskID] }) { return cached }
        guard let loaded = BackgroundHandoffPlanStore.load(taskID: taskID, paths: paths) else { return nil }
        stateLock.withLock { handoffPlansByTaskID[taskID] = loaded }
        return loaded
    }

    /// `receiving`: bytes of unfinished parts, known only while the app follows them.
    private func reportCumulativeProgress(
        forTaskID taskID: String, receiving: Int64? = nil, speed: (Int64) -> Int64 = { _ in 0 }
    ) async {
        guard receiving != nil || !isFinishingStartedParts(taskID) else { return }
        guard let allChunks = try? await store.fetchChunks(taskID: taskID, states: nil) else { return }
        let plan = loadOrCacheHandoffPlan(forTaskID: taskID)
        let planStreamsByIndex = Dictionary(uniqueKeysWithValues: (plan?.streams ?? []).map { ($0.streamIndex, $0) })

        let completedChunkBytes = (receiving ?? 0) + allChunks
            .filter { ($0.state == .completed && $0.localFilePath == nil) || $0.state == .reconciled }
            .reduce(Int64(0)) { partial, chunk in
                if chunk.isWholeFile {
                    let finalPath = Self.finalFilePath(forPartPath: chunk.partFilePath)
                    let diskSize = (try? FileManager.default.attributesOfItem(atPath: finalPath)[.size] as? NSNumber)?.int64Value ?? 0
                    return partial + (diskSize > 0 ? diskSize : (planStreamsByIndex[chunk.streamIndex]?.totalBytes ?? 0))
                }
                return partial + max(0, chunk.endOffset - chunk.startOffset)
            }

        let totalBytes: Int64
        let cumulativeDoneBytes: Int64
        if let plan, plan.totalBytes > 0 {
            totalBytes = max(plan.totalBytes, plan.preHandoffDownloadedBytes + completedChunkBytes)
            cumulativeDoneBytes = min(totalBytes, plan.preHandoffDownloadedBytes + completedChunkBytes)
        } else {
            totalBytes = max(
                completedChunkBytes,
                allChunks.reduce(Int64(0)) { $0 + ($1.isWholeFile ? 0 : max(0, $1.endOffset - $1.startOffset)) }
            )
            cumulativeDoneBytes = completedChunkBytes
        }

        // Flushing the last byte does not prove the import accepted every stream.
        let fraction = totalBytes > 0 ? min(max(Double(cumulativeDoneBytes) / Double(totalBytes), 0), 0.9999) : 0
        await progressStore.update(TaskProgress(
            taskID: LiveProgressStore.videoKey(for: taskID),
            fractionCompleted: fraction,
            downloadedBytes: cumulativeDoneBytes,
            totalBytes: totalBytes > 0 ? totalBytes : nil,
            speedBytesPerSecond: speed(cumulativeDoneBytes),
            stageLabel: "后台下载中"
        ))
    }

    private func activeSessionTaskIDs() async -> [String] {
        guard let existingSession = stateLock.withLock({ session }) else { return [] }
        var seen: Set<String> = []
        return (await existingSession.allTasks).compactMap { task in
            guard let taskID = Self.taskID(from: task), seen.insert(taskID).inserted else { return nil }
            return taskID
        }
    }

    /// For tests.
    func sessionTasks() async -> [URLSessionTask] { await getOrCreateURLSession().allTasks }

    private func cancelSessionTasks(forTaskID taskID: String, reattachIfNeeded: Bool = false) async -> Int {
        var targetSession = stateLock.withLock { session }
        #if os(iOS)
        if targetSession == nil && reattachIfNeeded && customSessionConfiguration == nil {
            targetSession = getOrCreateURLSession()
        }
        #endif
        guard let targetSession else { return 0 }
        var cancelled = 0
        for task in await targetSession.allTasks where Self.taskID(from: task) == taskID {
            task.cancel()
            cancelled += 1
        }
        return cancelled
    }

    private static func taskID(from task: URLSessionTask) -> String? { metadata(of: task)?.taskID }

    private static func metadata(of task: URLSessionTask) -> ChunkTaskMetadata? {
        task.taskDescription?.data(using: .utf8).flatMap { try? JSONDecoder().decode(ChunkTaskMetadata.self, from: $0) }
    }

    private func drainDelegateQueue() async {
        await withCheckedContinuation { continuation in
            delegateQueue.addOperation { continuation.resume() }
        }
    }

    private func removeBackgroundChunksDirectoryContents(forTaskID taskID: String) async {
        let bgDir = paths.backgroundChunksDirectory(forTaskID: taskID)
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(at: bgDir, includingPropertiesForKeys: nil) else { return }
            for item in items { try? fm.removeItem(at: item) }
        }.value
    }

    private func waitForPendingDelegateWrites() async {
        await withCheckedContinuation { continuation in
            pendingDelegateWrites.notify(queue: DispatchQueue.global(qos: .utility)) {
                continuation.resume()
            }
        }
    }

    internal static func finalFilePath(forPartPath partPath: String) -> String {
        if partPath.hasSuffix(".part") {
            return String(partPath.dropLast(".part".count))
        }
        return partPath
    }

    internal static func looksLikeErrorPage(at fileURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 1024), !head.isEmpty else { return false }
        return looksLikeErrorPage(head: head)
    }

    internal static func looksLikeErrorPage(head: Data) -> Bool {
        var slice = head[...]
        if slice.count >= 3,
           slice[slice.startIndex] == 0xEF,
           slice[slice.index(slice.startIndex, offsetBy: 1)] == 0xBB,
           slice[slice.index(slice.startIndex, offsetBy: 2)] == 0xBF {
            slice = slice.dropFirst(3)
        }
        let trimmed = slice.drop { byte in
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
        }
        let prefix = String(decoding: trimmed.prefix(16), as: UTF8.self).lowercased()
        if ["<!doctype", "<html", "<?xml", "<head", "<body", "<script", "<meta"].contains(where: prefix.hasPrefix) { return true }
        // Like `is_reply` in app/fastdl.py: a busy server can answer 200 with one sentence. Pictures and sound always
        // hold bytes that are not text.
        guard (2..<1024).contains(head.count), let text = String(data: head, encoding: .utf8) else { return false }
        return !text.unicodeScalars.contains { $0.value < 0x20 && ![0x09, 0x0A, 0x0D].contains($0.value) }
    }

    private static func moveWholeFileToFinal(from sourceURL: URL, partFilePath: String) throws -> String {
        let fm = FileManager.default
        let finalPath = finalFilePath(forPartPath: partFilePath)
        let finalURL = URL(fileURLWithPath: finalPath)
        try fm.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        excludeFromBackup(finalURL.deletingLastPathComponent())
        if fm.fileExists(atPath: finalPath) {
            _ = try fm.replaceItemAt(finalURL, withItemAt: sourceURL)
        } else {
            try fm.moveItem(at: sourceURL, to: finalURL)
        }
        excludeFromBackup(finalURL)
        if partFilePath != finalPath {
            try? fm.removeItem(atPath: partFilePath)
            try? fm.removeItem(atPath: partFilePath + ".vdstate")
            try? fm.removeItem(atPath: partFilePath + ".vdstate.tmp")
        }
        return finalPath
    }

    private static func ensureWholeFileReady(chunk: BackgroundChunkRecord) -> String? {
        let fm = FileManager.default
        let finalPath = finalFilePath(forPartPath: chunk.partFilePath)
        if fm.fileExists(atPath: finalPath),
           let size = (try? fm.attributesOfItem(atPath: finalPath)[.size] as? NSNumber)?.int64Value,
           size > 0 {
            return finalPath
        }
        guard let localPath = chunk.localFilePath, !localPath.isEmpty, fm.fileExists(atPath: localPath) else {
            return nil
        }
        let localURL = URL(fileURLWithPath: localPath)
        guard let size = (try? fm.attributesOfItem(atPath: localPath)[.size] as? NSNumber)?.int64Value,
              size > 0,
              !looksLikeErrorPage(at: localURL) else {
            return nil
        }
        return try? moveWholeFileToFinal(from: localURL, partFilePath: chunk.partFilePath)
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

private actor TaskSerialGate {
    private var lockedKeys: Set<String> = []
    private var waitersByKey: [String: [CheckedContinuation<Void, Never>]] = [:]

    func withLock<T: Sendable>(for key: String, _ operation: () async throws -> T) async rethrows -> T {
        while lockedKeys.contains(key) {
            await withCheckedContinuation { waitersByKey[key, default: []].append($0) }
        }
        lockedKeys.insert(key)
        defer {
            lockedKeys.remove(key)
            if var waiters = waitersByKey[key], !waiters.isEmpty {
                let next = waiters.removeFirst()
                waitersByKey[key] = waiters.isEmpty ? nil : waiters
                next.resume()
            }
        }
        return try await operation()
    }
}

internal struct ChunkTaskMetadata: Codable, Sendable {
    let chunkID: Int64
    let taskID: String
    let streamIndex: Int
    let startOffset: Int64
    let endOffset: Int64
    let expectedTotal: Int64?
    let partFilePath: String
    let headers: [String: String]
    let urlCandidates: [String]
    let urlIndex: Int

    func accepts(_ response: URLResponse?) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        if let tag = headers["If-Match"], let returned = http.value(forHTTPHeaderField: "ETag"),
           tag != returned { return false }
        let range = http.value(forHTTPHeaderField: "Content-Range")
        if endOffset < 0 {
            return startOffset == 0 && http.statusCode == 200 && range == nil
        }
        guard let expectedTotal, startOffset >= 0, startOffset < endOffset,
              endOffset <= expectedTotal else { return false }
        if http.statusCode == 200 {
            return startOffset == 0 && endOffset == expectedTotal && range == nil
        }
        guard http.statusCode == 206, let range else { return false }
        let fields = range.split(separator: " ", maxSplits: 1)
        guard fields.count == 2, fields[0].lowercased() == "bytes" else { return false }
        return fields[1] == "\(startOffset)-\(endOffset - 1)/\(expectedTotal)"
    }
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
    let approximate_size: Bool?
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
            approximateSize: approximate_size,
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
