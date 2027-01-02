import Foundation
import os
#if canImport(CoreMedia)
import CoreMedia
#endif
#if canImport(VideoToolbox)
import VideoToolbox
#endif

/// Concrete `HostServices` bridging reverse callbacks from embedded Python (`_ldhost.call`) to Swift services.
///
/// Safety rule (PLAN.md §5.1 / §15.1):
/// - `_ldhost.call` releases the GIL in `PyHost.c` before invoking `makePyHostCallback()`.
/// - None of these handlers may ever synchronously re-enter `pyhost_call`.
public final class HostServicesImpl: HostServices, @unchecked Sendable {
    private static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "HostServices")

    private struct CommentThrottleState {
        var lastEmit: ContinuousClock.Instant?
        var lastStage: String?
        var pending: CommentProgress?
        var flushTask: Task<Void, Never>?
    }

    private let keychainStore: KeychainStore
    private let jsRunner: JSRunner
    private let pageFetcher: PageFetcher
    private let progressStore: any ProgressStore
    private let containerProbe: @Sendable (_ codec: String, _ width: Int, _ height: Int, _ fps: Double, _ isHDR: Bool) -> String
    private let progressThrottleInterval: Duration
    private let clock = ContinuousClock()

    private let registryLock = NSLock()
    private var parseNoteHandlers: [String: @Sendable (String) -> Bool] = [:]
    private var commentProgressHandlers: [String: @Sendable (CommentProgress) -> Void] = [:]
    private var commentThrottleStates: [String: CommentThrottleState] = [:]
    private var clipRetryHandlers: [String: @Sendable (String) -> Void] = [:]
    private var coreUpdateProgressHandler: (@Sendable (Double) -> Void)?
    private var lastCoreUpdateEmit: ContinuousClock.Instant?
    private var pendingCoreUpdateFraction: Double?
    private var coreUpdateFlushTask: Task<Void, Never>?
    private var downloadProgressObserver: (@Sendable (_ taskID: String, _ completedBytes: Int64, _ totalBytes: Int64) -> Void)?
    private var downloadProgressMinInterval: Duration = .seconds(1)
    private var downloadProgressLastEmit: [String: ContinuousClock.Instant] = [:]

    public init(
        keychainStore: KeychainStore = KeychainStore(),
        jsRunner: JSRunner = JSRunner(),
        pageFetcher: PageFetcher = PageFetcher(),
        progressStore: any ProgressStore = FakeProgressStore(),
        containerProbe: (@Sendable (_ codec: String, _ width: Int, _ height: Int, _ fps: Double, _ isHDR: Bool) -> String)? = nil,
        progressThrottleInterval: Duration = .milliseconds(250)
    ) {
        self.keychainStore = keychainStore
        self.jsRunner = jsRunner
        self.pageFetcher = pageFetcher
        self.progressStore = progressStore
        self.containerProbe = containerProbe ?? { codec, width, height, fps, isHDR in
            Self.defaultContainerProbe(codec: codec, width: width, height: height, fps: fps, isHDR: isHDR)
        }
        self.progressThrottleInterval = progressThrottleInterval
    }

    deinit {
        coreUpdateFlushTask?.cancel()
        for state in commentThrottleStates.values {
            state.flushTask?.cancel()
        }
        downloadProgressLastEmit.removeAll()
        downloadProgressObserver = nil
    }

    /// Returns `true` when the underlying `KeychainStore` uses `SystemKeychainBacking`.
    public var usesSystemKeychainBacking: Bool {
        keychainStore.usesSystemKeychainBacking
    }

    /// Returns `true` when the underlying `KeychainStore` uses `InMemoryKeychainBacking`.
    public var usesInMemoryKeychainBacking: Bool {
        keychainStore.usesInMemoryBacking
    }

    // MARK: - Dynamic Callback Registration (used by Parse/CoreUpdate/Clip services)

    public func registerParseNoteHandler(cardID: String, handler: @escaping @Sendable (String) -> Bool) {
        registryLock.lock()
        parseNoteHandlers[cardID] = handler
        registryLock.unlock()
    }

    public func unregisterParseNoteHandler(cardID: String) {
        registryLock.lock()
        parseNoteHandlers.removeValue(forKey: cardID)
        registryLock.unlock()
    }

    public func registerCoreUpdateProgressHandler(_ handler: @escaping @Sendable (Double) -> Void) {
        registryLock.lock()
        coreUpdateFlushTask?.cancel()
        coreUpdateFlushTask = nil
        lastCoreUpdateEmit = nil
        pendingCoreUpdateFraction = nil
        coreUpdateProgressHandler = handler
        registryLock.unlock()
    }

    public func clearCoreUpdateProgressHandler() {
        registryLock.lock()
        coreUpdateFlushTask?.cancel()
        coreUpdateFlushTask = nil
        lastCoreUpdateEmit = nil
        pendingCoreUpdateFraction = nil
        coreUpdateProgressHandler = nil
        registryLock.unlock()
    }

    public func registerCommentProgressHandler(jobID: String, handler: @escaping @Sendable (CommentProgress) -> Void) {
        registryLock.lock()
        commentThrottleStates[jobID]?.flushTask?.cancel()
        commentThrottleStates.removeValue(forKey: jobID)
        commentProgressHandlers[jobID] = handler
        registryLock.unlock()
    }

    public func unregisterCommentProgressHandler(jobID: String) {
        registryLock.lock()
        commentThrottleStates[jobID]?.flushTask?.cancel()
        commentThrottleStates.removeValue(forKey: jobID)
        commentProgressHandlers.removeValue(forKey: jobID)
        registryLock.unlock()
    }

    public func registerClipRetryHandler(taskID: String, handler: @escaping @Sendable (String) -> Void) {
        registryLock.lock()
        clipRetryHandlers[taskID] = handler
        registryLock.unlock()
    }

    public func unregisterClipRetryHandler(taskID: String) {
        registryLock.lock()
        clipRetryHandlers.removeValue(forKey: taskID)
        registryLock.unlock()
    }

    /// Registers a synchronously throttled observer for Python `progress.download` callbacks
    /// (used to drive iOS 26 `BGContinuedProcessingTask` progress at ~1 Hz with zero hot-path `Task` allocations).
    public func setDownloadProgressObserver(
        minInterval: Duration = .seconds(1),
        _ handler: (@Sendable (_ taskID: String, _ completedBytes: Int64, _ totalBytes: Int64) -> Void)?
    ) {
        registryLock.lock()
        downloadProgressObserver = handler
        downloadProgressMinInterval = max(.zero, minInterval)
        downloadProgressLastEmit.removeAll()
        registryLock.unlock()
    }

    internal var downloadProgressThrottleEntryCount: Int {
        registryLock.lock()
        defer { registryLock.unlock() }
        return downloadProgressLastEmit.count
    }

    // MARK: - HostServices Protocol

    public func evaluateJavaScript(_ script: String) async throws -> String {
        try await jsRunner.evaluate(script)
    }

    public func isJavaScriptAvailable() async -> Bool {
        jsRunner.isAvailable()
    }

    public func encrypt(_ data: Data) async throws -> Data {
        try keychainStore.encrypt(data)
    }

    public func decrypt(_ data: Data) async throws -> Data {
        try keychainStore.decrypt(data)
    }

    public func containerForCodec(codec: String, width: Int, height: Int, fps: Double, isHDR: Bool) async -> String {
        containerProbe(codec, width, height, fps, isHDR)
    }

    public func fetchPageHTML(url: String, marks: [String]) async throws -> String? {
        try await pageFetcher.fetch(url: url, marks: marks)
    }

    public func watchPageMedia(url: String, autoplayScript: String) async throws -> String {
        try await pageFetcher.watch(url: url, autoplayScript: autoplayScript)
    }

    private static func normalizeDownloadProgress(_ progress: TaskProgress) -> TaskProgress {
        let normalizedID: String
        if progress.taskID.hasPrefix("video:") || progress.taskID.hasPrefix("pan:") {
            normalizedID = progress.taskID
        } else {
            normalizedID = "video:\(progress.taskID)"
        }
        return TaskProgress(
            taskID: normalizedID,
            fractionCompleted: progress.fractionCompleted,
            downloadedBytes: progress.downloadedBytes,
            totalBytes: progress.totalBytes,
            speedBytesPerSecond: progress.speedBytesPerSecond,
            stageLabel: progress.stageLabel
        )
    }

    public func handleDownloadProgress(_ progress: TaskProgress) async {
        let normalized = Self.normalizeDownloadProgress(progress)
        await progressStore.update(normalized)
    }

    public func handleCoreUpdateProgress(_ fraction: Double) async {
        dispatchThrottledCoreUpdateProgress(fraction)
    }

    public func handleCommentProgress(jobID: String, progress: CommentProgress) async {
        dispatchThrottledCommentProgress(jobID: jobID, progress: progress)
    }

    public func handleParseNote(cardID: String, text: String) async -> Bool {
        lookupParseNoteHandler(cardID: cardID)?(text) ?? true
    }

    public func handleClipRetry(taskID: String, text: String) async {
        lookupClipRetryHandler(taskID: taskID)?(text)
    }

    private func lookupParseNoteHandler(cardID: String) -> (@Sendable (String) -> Bool)? {
        registryLock.lock()
        defer { registryLock.unlock() }
        return parseNoteHandlers[cardID]
    }

    private func lookupClipRetryHandler(taskID: String) -> (@Sendable (String) -> Void)? {
        registryLock.lock()
        defer { registryLock.unlock() }
        return clipRetryHandlers[taskID]
    }

    private func notifyDownloadProgressObserverIfNeeded(
        taskID: String,
        completedBytes: Int64,
        totalBytes: Int64,
        fraction: Double
    ) {
        guard !taskID.isEmpty else { return }
        var observerToCall: (@Sendable (_ taskID: String, _ completedBytes: Int64, _ totalBytes: Int64) -> Void)?

        registryLock.lock()
        if let observer = downloadProgressObserver {
            let isComplete = fraction >= 1.0
            if isComplete {
                downloadProgressLastEmit.removeValue(forKey: taskID)
                observerToCall = observer
            } else {
                let now = clock.now
                let interval = downloadProgressMinInterval
                let canEmitNow: Bool
                if interval <= .zero {
                    canEmitNow = true
                } else if let lastEmit = downloadProgressLastEmit[taskID] {
                    canEmitNow = (now - lastEmit) >= interval
                } else {
                    canEmitNow = true
                }
                if canEmitNow {
                    downloadProgressLastEmit[taskID] = now
                    if downloadProgressLastEmit.count > 64 {
                        let staleCutoff = max(interval * 60, .seconds(300))
                        downloadProgressLastEmit = downloadProgressLastEmit.filter { (now - $0.value) < staleCutoff }
                    }
                    observerToCall = observer
                }
            }
        }
        registryLock.unlock()

        observerToCall?(taskID, completedBytes, totalBytes)
    }

    private func dispatchThrottledCoreUpdateProgress(_ fraction: Double) {
        let now = clock.now
        var handlerToCall: (@Sendable (Double) -> Void)?

        registryLock.lock()
        if let handler = coreUpdateProgressHandler {
            let interval = progressThrottleInterval
            let isTerminal = fraction <= 0 || fraction >= 1.0
            let canEmitNow = interval <= .zero
                || isTerminal
                || lastCoreUpdateEmit == nil
                || (now - lastCoreUpdateEmit!) >= interval
            if canEmitNow {
                coreUpdateFlushTask?.cancel()
                coreUpdateFlushTask = nil
                pendingCoreUpdateFraction = nil
                lastCoreUpdateEmit = now
                handlerToCall = handler
            } else {
                pendingCoreUpdateFraction = fraction
                if coreUpdateFlushTask == nil, let lastEmit = lastCoreUpdateEmit {
                    let remaining = interval - (now - lastEmit)
                    coreUpdateFlushTask = Task.detached(priority: .utility) { [weak self] in
                        do {
                            try await Task.sleep(for: remaining)
                        } catch {
                            return
                        }
                        self?.flushPendingCoreUpdateProgress()
                    }
                }
            }
        }
        registryLock.unlock()

        handlerToCall?(fraction)
    }

    private func flushPendingCoreUpdateProgress() {
        var handlerToCall: (@Sendable (Double) -> Void)?
        var valueToEmit: Double?

        registryLock.lock()
        coreUpdateFlushTask = nil
        if let pending = pendingCoreUpdateFraction, let handler = coreUpdateProgressHandler {
            pendingCoreUpdateFraction = nil
            lastCoreUpdateEmit = clock.now
            handlerToCall = handler
            valueToEmit = pending
        }
        registryLock.unlock()

        if let valueToEmit {
            handlerToCall?(valueToEmit)
        }
    }

    private func dispatchThrottledCommentProgress(jobID: String, progress: CommentProgress) {
        let now = clock.now
        var handlerToCall: (@Sendable (CommentProgress) -> Void)?

        registryLock.lock()
        if let handler = commentProgressHandlers[jobID] {
            var state = commentThrottleStates[jobID] ?? CommentThrottleState()
            let interval = progressThrottleInterval
            let stageChanged = state.lastStage != nil && state.lastStage != progress.stage
            let canEmitNow = interval <= .zero
                || state.lastEmit == nil
                || stageChanged
                || (now - state.lastEmit!) >= interval
            if canEmitNow {
                state.flushTask?.cancel()
                state.flushTask = nil
                state.pending = nil
                state.lastEmit = now
                state.lastStage = progress.stage
                commentThrottleStates[jobID] = state
                handlerToCall = handler
            } else {
                state.pending = progress
                if state.flushTask == nil, let lastEmit = state.lastEmit {
                    let remaining = interval - (now - lastEmit)
                    state.flushTask = Task.detached(priority: .utility) { [weak self] in
                        do {
                            try await Task.sleep(for: remaining)
                        } catch {
                            return
                        }
                        self?.flushPendingCommentProgress(jobID: jobID)
                    }
                }
                commentThrottleStates[jobID] = state
            }
        }
        registryLock.unlock()

        handlerToCall?(progress)
    }

    private func flushPendingCommentProgress(jobID: String) {
        var handlerToCall: (@Sendable (CommentProgress) -> Void)?
        var progressToEmit: CommentProgress?

        registryLock.lock()
        if var state = commentThrottleStates[jobID] {
            state.flushTask = nil
            if let pending = state.pending, let handler = commentProgressHandlers[jobID] {
                state.pending = nil
                state.lastEmit = clock.now
                state.lastStage = pending.stage
                commentThrottleStates[jobID] = state
                handlerToCall = handler
                progressToEmit = pending
            } else {
                commentThrottleStates[jobID] = state
            }
        }
        registryLock.unlock()

        if let progressToEmit {
            handlerToCall?(progressToEmit)
        }
    }

    // MARK: - Synchronous PyHost C-Callback Adapter (GIL Released)

    /// Builds the synchronous callback registered with `PyHostTransport.setHostHandler`.
    public func makePyHostCallback() -> @Sendable (_ kind: String, _ payloadJSON: String) -> String {
        { [weak self] kind, payloadJSON in
            guard let self else {
                return Self.encodeJSON(["ok": false, "error": "HostServices released"])
            }
            return self.handleSyncCallback(kind: kind, payloadJSON: payloadJSON)
        }
    }

    private func handleSyncCallback(kind: String, payloadJSON: String) -> String {
        let payload = Self.decodeJSONObject(payloadJSON)

        switch kind {
        case HostCallbackKind.cryptoEncrypt:
            guard let b64 = payload["b64"] as? String,
                  let raw = Data(base64Encoded: b64) else {
                return Self.encodeJSON(["ok": false, "error": "Invalid base64 plaintext"])
            }
            do {
                let cipher = try keychainStore.encrypt(raw)
                return Self.encodeJSON(["ok": true, "b64": cipher.base64EncodedString()])
            } catch {
                return Self.encodeJSON(["ok": false, "error": error.localizedDescription])
            }

        case HostCallbackKind.cryptoDecrypt:
            guard let b64 = payload["b64"] as? String,
                  let raw = Data(base64Encoded: b64) else {
                return Self.encodeJSON(["ok": false, "error": "Invalid base64 ciphertext"])
            }
            do {
                let plain = try keychainStore.decrypt(raw)
                return Self.encodeJSON(["ok": true, "b64": plain.base64EncodedString()])
            } catch {
                return Self.encodeJSON(["ok": false, "error": error.localizedDescription])
            }

        case HostCallbackKind.capsContainerFor:
            let codec = (payload["codec"] as? String) ?? ""
            let width = Self.intValue(payload["width"]) ?? 0
            let height = Self.intValue(payload["height"]) ?? 0
            let fps = Self.doubleValue(payload["fps"]) ?? 0
            let isHDR = (payload["hdr"] as? Bool) ?? false
            let container = containerProbe(codec, width, height, fps, isHDR)
            return Self.encodeJSON(["container": container])

        case HostCallbackKind.jsAvailable:
            return Self.encodeJSON(["ok": jsRunner.isAvailable(), "available": jsRunner.isAvailable()])

        case HostCallbackKind.jsEvaluate:
            let script = (payload["script"] as? String) ?? ""
            let timeout = Self.doubleValue(payload["timeoutSec"]) ?? 120
            let result = Self.awaitAsync(timeout: timeout + 5) {
                try await self.jsRunner.evaluate(script, timeoutSeconds: timeout)
            }
            switch result {
            case .success(let output):
                return Self.encodeJSON(["ok": true, "output": output])
            case .failure(let error):
                return Self.encodeJSON(["ok": false, "error": error.localizedDescription])
            }

        case HostCallbackKind.pageFetch:
            let url = (payload["url"] as? String) ?? ""
            let marks = (payload["marks"] as? [String]) ?? []
            let result = Self.awaitAsync(timeout: 20) {
                try await self.pageFetcher.fetch(url: url, marks: marks) ?? ""
            }
            switch result {
            case .success(let html):
                return Self.encodeJSON(["html": html])
            case .failure(let error):
                Self.logger.warning("page.fetch failed: \(error.localizedDescription)")
                return Self.encodeJSON(["html": ""])
            }

        case HostCallbackKind.pageWatch:
            let url = (payload["url"] as? String) ?? ""
            let script = (payload["script"] as? String) ?? ""
            let result = Self.awaitAsync(timeout: 50) {
                try await self.pageFetcher.watch(url: url, autoplayScript: script)
            }
            switch result {
            case .success(let json):
                return json
            case .failure(let error):
                Self.logger.warning("page.watch failed: \(error.localizedDescription)")
                return PageFetcher.emptyWatchJSON(url: url)
            }

        case HostCallbackKind.postsOpen:
            let key = (payload["key"] as? String) ?? ""
            let url = (payload["url"] as? String) ?? ""
            let observer = (payload["observer"] as? String) ?? ""
            let login = (payload["login"] as? String) ?? ""
            let posts = pageFetcher.posts
            let opened = Self.awaitAsync(timeout: 5) {
                await posts.open(key: key, url: url, observer: observer, login: login)
            }
            if case .success(true) = opened { return Self.encodeJSON(["ok": true]) }
            Task { await posts.close(key: key) }
            return Self.encodeJSON(["ok": false])

        case HostCallbackKind.postsRead:
            let key = (payload["key"] as? String) ?? ""
            let script = (payload["script"] as? String) ?? ""
            let posts = pageFetcher.posts
            let read = Self.awaitAsync(timeout: 3) { await posts.read(key: key, script: script) }
            return Self.encodeJSON(["ok": true, "text": (try? read.get()) ?? ""])

        case HostCallbackKind.postsVerify:
            let key = (payload["key"] as? String) ?? ""
            let posts = pageFetcher.posts
            let same = Self.awaitAsync(timeout: 3) { await posts.verifyLogin(key: key) }
            return Self.encodeJSON(["ok": (try? same.get()) ?? false])

        case HostCallbackKind.postsClose:
            let key = (payload["key"] as? String) ?? ""
            let posts = pageFetcher.posts
            Task { await posts.close(key: key) }
            return Self.encodeJSON(["ok": true])

        case HostCallbackKind.progressDownload:
            let taskID = (payload["task_id"] as? String) ?? ""
            let done = Self.int64Value(payload["done"]) ?? 0
            let totalRaw = Self.int64Value(payload["total"]) ?? 0
            let total: Int64? = totalRaw > 0 ? totalRaw : nil
            let speed = Self.int64Value(payload["speed"]) ?? 0
            let stage = (payload["stage"] as? String) ?? ""
            let fraction: Double = if let total, total > 0 {
                min(max(Double(done) / Double(total), 0), 1)
            } else {
                0
            }
            let progress = TaskProgress(
                taskID: taskID,
                fractionCompleted: fraction,
                downloadedBytes: done,
                totalBytes: total,
                speedBytesPerSecond: speed,
                stageLabel: stage
            )
            let normalized = Self.normalizeDownloadProgress(progress)
            if let liveStore = progressStore as? LiveProgressStore {
                // Fast synchronous lock-protected path (zero Task allocation / zero actor contention).
                liveStore.updateSync(normalized)
            } else {
                // Fire-and-forget: never block the Python download thread on custom ProgressStore actors.
                Task.detached(priority: .utility) { [weak self] in
                    await self?.handleDownloadProgress(progress)
                }
            }
            notifyDownloadProgressObserverIfNeeded(
                taskID: taskID,
                completedBytes: max(0, done),
                totalBytes: max(0, totalRaw),
                fraction: fraction
            )
            return "{\"ok\":true}"

        case HostCallbackKind.progressCoreUpdate:
            let fraction = Self.doubleValue(payload["fraction"]) ?? 0
            dispatchThrottledCoreUpdateProgress(fraction)
            return "{\"ok\":true}"

        case HostCallbackKind.progressComments:
            let jobID = (payload["job_id"] as? String) ?? ""
            let progress = CommentProgress(
                stage: (payload["stage"] as? String) ?? "",
                fetchedMain: Self.intValue(payload["fetched_main"]) ?? 0,
                fetchedSub: Self.intValue(payload["fetched_sub"]) ?? 0,
                fetchedPictures: Self.intValue(payload["fetched_pictures"]) ?? 0
            )
            dispatchThrottledCommentProgress(jobID: jobID, progress: progress)
            return "{\"ok\":true}"

        case HostCallbackKind.parseNote:
            let cardID = (payload["card_id"] as? String) ?? ""
            let text = (payload["text"] as? String) ?? ""
            registryLock.lock()
            let handler = parseNoteHandlers[cardID]
            registryLock.unlock()
            let alive = handler?(text) ?? true
            return Self.encodeJSON(["alive": alive])

        case HostCallbackKind.clipRetry:
            let taskID = (payload["task_id"] as? String) ?? ""
            let text = (payload["text"] as? String) ?? ""
            registryLock.lock()
            let handler = clipRetryHandlers[taskID]
            registryLock.unlock()
            handler?(text)
            return "{\"ok\":true}"

        default:
            return Self.encodeJSON(["ok": false, "error": "Unsupported host callback kind: \(kind)"])
        }
    }

    // MARK: - Default VideoToolbox Media Capability Probe (PLAN.md §5.1 / §5.4)

    public static func defaultContainerProbe(
        codec: String,
        width: Int,
        height: Int,
        fps: Double,
        isHDR: Bool
    ) -> String {
        let fam = codec.lowercased()
        switch fam {
        case "vp9":
            // iOS AVFoundation cannot open WebM / VP9; exclude VP9 formats from option list.
            return ""
        case "av1":
            #if canImport(VideoToolbox) && canImport(CoreMedia)
            return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) ? "mp4" : ""
            #else
            return ""
            #endif
        case "h264", "avc":
            return "mp4"
        case "h265", "hevc":
            #if canImport(VideoToolbox) && canImport(CoreMedia)
            return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? "mp4" : ""
            #else
            return "mp4"
            #endif
        default:
            return ""
        }
    }

    // MARK: - Helpers

    private static func awaitAsync<T: Sendable>(
        timeout: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) -> Result<T, Error> {
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task.detached(priority: .userInitiated) {
            do {
                box.set(.success(try await operation()))
            } catch {
                box.set(.failure(error))
            }
            sem.signal()
        }
        let waitResult = sem.wait(timeout: .now() + max(1, timeout))
        if waitResult == .timedOut {
            return .failure(JSRunnerError.timedOut(timeout))
        }
        return box.get() ?? .failure(JSRunnerError.emptyResult)
    }

    private static func decodeJSONObject(_ raw: String) -> [String: Any] {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private static func encodeJSON(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error\":\"JSON encoding failed\"}"
        }
        return str
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let v = raw as? Int { return v }
        if let v = raw as? Int64 { return Int(v) }
        if let v = raw as? Double { return Int(v) }
        if let v = raw as? String { return Int(v) }
        return nil
    }

    private static func int64Value(_ raw: Any?) -> Int64? {
        if let v = raw as? Int64 { return v }
        if let v = raw as? Int { return Int64(v) }
        if let v = raw as? Double { return Int64(v) }
        if let v = raw as? String { return Int64(v) }
        return nil
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let v = raw as? Double { return v }
        if let v = raw as? Int { return Double(v) }
        if let v = raw as? Int64 { return Double(v) }
        if let v = raw as? String { return Double(v) }
        return nil
    }
}

private final class ResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<T, Error>?

    func set(_ newValue: Result<T, Error>) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Result<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
