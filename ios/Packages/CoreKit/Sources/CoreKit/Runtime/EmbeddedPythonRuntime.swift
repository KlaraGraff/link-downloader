import Foundation
import os

/// Async FIFO counting semaphore that never blocks Swift cooperative executor threads.
public actor AsyncSemaphore {
    private var maxPermits: Int
    private var activeCount: Int = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    public init(limit: Int) {
        self.maxPermits = max(1, limit)
    }

    public func updateLimit(_ newLimit: Int) {
        maxPermits = max(1, newLimit)
        drainWaiters()
    }

    public func acquire() async throws {
        try Task.checkCancellation()
        if activeCount < maxPermits {
            activeCount += 1
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                if activeCount < maxPermits {
                    activeCount += 1
                    cont.resume()
                    return
                }
                waiters.append((waiterID, cont))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    public func release() {
        activeCount = max(0, activeCount - 1)
        drainWaiters()
    }

    public func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func cancelWaiter(id: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: idx)
        removed.continuation.resume(throwing: CancellationError())
    }

    private func drainWaiters() {
        while activeCount < maxPermits, !waiters.isEmpty {
            let next = waiters.removeFirst()
            activeCount += 1
            next.continuation.resume()
        }
    }
}

/// Embedded CPython runtime manager (PLAN.md §5.1 / §6 / §15.1).
///
/// Guarantees:
/// - Initializes Python on a dedicated background queue (never main thread).
/// - Executes synchronous `PyHostTransport.call` on a dedicated concurrent worker queue (never blocking Swift cooperative threads).
/// - Enforces concurrency caps: general parse = 3, queued (`needs_queue`) parse = 1, download = 1...3 (default 2).
/// - Cancellation calls (`cancel_task` / `cancel_parse` / `cancel_comments`) bypass parse/download limiters.
public actor EmbeddedPythonRuntime: PythonRuntime {
    private static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "PythonRuntime")

    private let transport: any PyHostTransport
    private let paths: StoragePaths
    private let pythonHome: String
    private let hostCallback: (@Sendable (_ kind: String, _ payloadJSON: String) -> String)?

    private let initQueue = DispatchQueue(
        label: "io.github.klaragraff.linkdownloader.pyinit",
        qos: .userInitiated
    )
    private let workerQueue = DispatchQueue(
        label: "io.github.klaragraff.linkdownloader.pyworker",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let controlQueue = DispatchQueue(
        label: "io.github.klaragraff.linkdownloader.pycontrol",
        qos: .userInteractive,
        attributes: .concurrent
    )

    private let parseSemaphore: AsyncSemaphore
    private let queuedParseSemaphore: AsyncSemaphore
    private let downloadSemaphore: AsyncSemaphore

    private var isStarted = false
    private var startupTask: Task<Void, Error>?
    private var cachedDiagnostics = RuntimeDiagnostics(
        pythonVersion: "",
        ytdlpVersion: "",
        extractorCount: 0,
        preloadDurationMs: 0,
        isReady: false
    )

    public init(
        transport: any PyHostTransport,
        paths: StoragePaths = .live(),
        pythonHome: String,
        hostServices: HostServicesImpl? = nil,
        hostCallback: (@Sendable (_ kind: String, _ payloadJSON: String) -> String)? = nil,
        maxConcurrentParses: Int = 3,
        maxConcurrentDownloads: Int = 2
    ) {
        self.transport = transport
        self.paths = paths
        self.pythonHome = pythonHome
        self.hostCallback = hostCallback ?? hostServices?.makePyHostCallback()
        self.parseSemaphore = AsyncSemaphore(limit: max(1, maxConcurrentParses))
        self.queuedParseSemaphore = AsyncSemaphore(limit: 1)
        self.downloadSemaphore = AsyncSemaphore(limit: min(max(maxConcurrentDownloads, 1), 3))
    }

    public func start() async throws {
        if isStarted {
            return
        }
        if let existing = startupTask {
            try await existing.value
            return
        }

        let task = Task<Void, Error> {
            try await performStartup()
        }
        startupTask = task
        do {
            try await task.value
            isStarted = true
            startupTask = nil
        } catch {
            startupTask = nil
            throw error
        }
    }

    public func preload() async throws -> RuntimeDiagnostics {
        if !isStarted {
            try await start()
        }
        let raw = try await invokeTransport(function: PythonBridgeFunction.preload, argsJSON: "{}")
        let diag = try Self.decodeEnvelopeData(RuntimeDiagnostics.self, from: raw, function: PythonBridgeFunction.preload)
        cachedDiagnostics = diag
        return diag
    }

    public func call(function: String, argsJSON: String) async throws -> String {
        guard isStarted else {
            throw PythonBridgeError.notStarted
        }

        switch function {
        case PythonBridgeFunction.cancelTask,
             PythonBridgeFunction.cancelParse,
             PythonBridgeFunction.cancelComments:
            return try await invokeTransport(function: function, argsJSON: argsJSON, highPriority: true)

        case PythonBridgeFunction.download:
            return try await downloadSemaphore.withPermit {
                try await self.invokeTransport(function: function, argsJSON: argsJSON)
            }

        case PythonBridgeFunction.parse:
            let queued = Self.shouldQueueParse(argsJSON: argsJSON)
            return try await withParsePermit(queued: queued) {
                try await self.invokeTransport(function: function, argsJSON: argsJSON)
            }

        default:
            return try await invokeTransport(function: function, argsJSON: argsJSON)
        }
    }

    /// Acquires the appropriate parse limiter (serial 1 for `needs_queue`, concurrent 3 otherwise).
    public func withParsePermit<T: Sendable>(
        queued: Bool,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        if queued {
            return try await queuedParseSemaphore.withPermit {
                try await self.parseSemaphore.withPermit(operation)
            }
        }
        return try await parseSemaphore.withPermit(operation)
    }

    public func cancelTask(taskID: String) async {
        guard isStarted, !taskID.isEmpty else { return }
        let args = Self.encodeArgs(["task_id": taskID])
        _ = try? await invokeTransport(function: PythonBridgeFunction.cancelTask, argsJSON: args, highPriority: true)
    }

    public func cancelParse(cardID: String) async {
        guard isStarted, !cardID.isEmpty else { return }
        let args = Self.encodeArgs(["card_id": cardID])
        _ = try? await invokeTransport(function: PythonBridgeFunction.cancelParse, argsJSON: args, highPriority: true)
    }

    public func applyPreferences(_ prefs: AppPreferences) async {
        await downloadSemaphore.updateLimit(min(max(prefs.maxConcurrentDownloads, 1), 3))
        guard isStarted else { return }
        _ = try? await invokeTransport(
            function: PythonBridgeFunction.setCodecPref,
            argsJSON: Self.encodeArgs(["pref": prefs.codecPreference.rawValue])
        )
        _ = try? await invokeTransport(
            function: PythonBridgeFunction.setShowHDR,
            argsJSON: Self.encodeArgs(["on": prefs.showHDR])
        )
        _ = try? await invokeTransport(
            function: PythonBridgeFunction.setConnections,
            argsJSON: Self.encodeArgs(["n": prefs.connectionsPerFile])
        )
        _ = try? await invokeTransport(
            function: PythonBridgeFunction.setKeepParsed,
            argsJSON: Self.encodeArgs(["n": prefs.keepParsedMinutes])
        )
        _ = try? await invokeTransport(
            function: PythonBridgeFunction.setParseGap,
            argsJSON: Self.encodeArgs(["n": prefs.parseGapSeconds])
        )
    }

    public func setProxy(_ proxy: String) async {
        guard isStarted else { return }
        _ = try? await invokeTransport(
            function: PythonBridgeFunction.setProxy,
            argsJSON: Self.encodeArgs(["proxy": proxy])
        )
    }

    public func diagnostics() async -> RuntimeDiagnostics {
        guard isStarted else {
            return cachedDiagnostics
        }
        do {
            let raw = try await invokeTransport(function: PythonBridgeFunction.diagnostics, argsJSON: "{}")
            let diag = try Self.decodeEnvelopeData(RuntimeDiagnostics.self, from: raw, function: PythonBridgeFunction.diagnostics)
            cachedDiagnostics = diag
            return diag
        } catch {
            return cachedDiagnostics
        }
    }

    // MARK: - Internal Startup & Dispatch

    private func performStartup() async throws {
        let fileManager = FileManager.default
        let appSupportURL = paths.applicationSupport
        let cachesURL = paths.pythonTempDir
        try fileManager.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: cachesURL, withIntermediateDirectories: true)

        if let hostCallback {
            transport.setHostHandler(hostCallback)
        }

        let transport = self.transport
        let pythonHome = self.pythonHome
        let appSupport = appSupportURL.path
        let caches = cachesURL.path

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            initQueue.async {
                do {
                    try transport.start(pythonHome: pythonHome, appSupport: appSupport, caches: caches)
                    cont.resume()
                } catch let err as PythonBridgeError {
                    cont.resume(throwing: err)
                } catch {
                    cont.resume(throwing: PythonBridgeError.startupFailed(error.localizedDescription))
                }
            }
        }

        // Run ios_bridge.dispatch("init", ...) right after CPython starts so android_bridge,
        // SecureStore backend, MediaCaps, PageFetcher, and IosJscJCP are all wired up.
        let initArgs = Self.encodeArgs([
            "files_dir": appSupport,
            "cache_dir": caches
        ])
        let initRaw = try await invokeTransport(function: PythonBridgeFunction.initialize, argsJSON: initArgs)
        if let diag = try? Self.decodeEnvelopeData(RuntimeDiagnostics.self, from: initRaw, function: PythonBridgeFunction.initialize) {
            cachedDiagnostics = diag
        } else {
            cachedDiagnostics = RuntimeDiagnostics(
                pythonVersion: cachedDiagnostics.pythonVersion,
                ytdlpVersion: cachedDiagnostics.ytdlpVersion,
                extractorCount: cachedDiagnostics.extractorCount,
                preloadDurationMs: cachedDiagnostics.preloadDurationMs,
                isReady: true
            )
        }
        Self.logger.info("EmbeddedPythonRuntime started (python=\(self.cachedDiagnostics.pythonVersion, privacy: .public))")
    }

    private func invokeTransport(
        function: String,
        argsJSON: String,
        highPriority: Bool = false
    ) async throws -> String {
        let transport = self.transport
        let targetQueue = highPriority ? controlQueue : workerQueue

        let raw: String = try await withCheckedThrowingContinuation { cont in
            targetQueue.async {
                do {
                    let response = try transport.call(function: function, argsJSON: argsJSON)
                    cont.resume(returning: response)
                } catch let err as PythonBridgeError {
                    cont.resume(throwing: err)
                } catch {
                    cont.resume(throwing: PythonBridgeError.remoteError(code: "transport_error", message: error.localizedDescription))
                }
            }
        }

        try Self.validateEnvelopeIfPresent(raw: raw, function: function)
        return raw
    }

    private static func validateEnvelopeIfPresent(raw: String, function: String) throws {
        guard let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ok = dict["ok"] as? Bool else {
            return
        }
        if !ok {
            let code = (dict["code"] as? String) ?? "remote_error"
            let message = (dict["error"] as? String) ?? "Python 调用失败"
            switch code {
            case "unknown_function":
                throw PythonBridgeError.unknownFunction(function)
            case "not_started":
                throw PythonBridgeError.notStarted
            case "cancelled":
                throw PythonBridgeError.cancelled
            default:
                throw PythonBridgeError.remoteError(code: code, message: message)
            }
        }
    }

    private static func shouldQueueParse(argsJSON: String) -> Bool {
        guard let data = argsJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        if let queued = dict["needs_queue"] as? Bool {
            return queued
        }
        if let queued = dict["queued"] as? Bool {
            return queued
        }
        return false
    }

    static func encodeArgs(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    static func decodeEnvelopeData<T: Decodable & Sendable>(
        _ type: T.Type,
        from raw: String,
        function: String
    ) throws -> T {
        guard let data = raw.data(using: .utf8) else {
            throw PythonBridgeError.decodingFailed("\(function): non-UTF8 response")
        }
        let decoder = JSONDecoder()
        if let env = try? decoder.decode(PythonBridgeEnvelope<T>.self, from: data) {
            if !env.ok {
                let code = env.code ?? "remote_error"
                let message = env.error ?? "Python 调用失败"
                if code == "unknown_function" {
                    throw PythonBridgeError.unknownFunction(function)
                }
                throw PythonBridgeError.remoteError(code: code, message: message)
            }
            if let payload = env.data {
                return payload
            }
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw PythonBridgeError.decodingFailed("\(function): \(error.localizedDescription)")
        }
    }
}

// MARK: - Shared JSON Bridge Helpers for CoreKit Services

enum PythonBridgeJSON {
    static func encode(_ object: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw PythonBridgeError.encodingFailed("Invalid JSON object")
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            guard let text = String(data: data, encoding: .utf8) else {
                throw PythonBridgeError.encodingFailed("Non-UTF8 encoded JSON")
            }
            return text
        } catch let err as PythonBridgeError {
            throw err
        } catch {
            throw PythonBridgeError.encodingFailed(error.localizedDescription)
        }
    }

    /// Extracts the `data` payload from `{"ok": true, "data": ...}` (or returns the top-level object if not wrapped).
    static func unwrapAny(_ raw: String, function: String) throws -> Any {
        guard let data = raw.data(using: .utf8) else {
            throw PythonBridgeError.decodingFailed("\(function): non-UTF8 JSON")
        }
        let obj: Any
        do {
            obj = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw PythonBridgeError.decodingFailed("\(function): \(error.localizedDescription)")
        }
        if let dict = obj as? [String: Any], let ok = dict["ok"] as? Bool {
            if !ok {
                let code = (dict["code"] as? String) ?? "remote_error"
                let message = (dict["error"] as? String) ?? "Python 调用失败"
                switch code {
                case "unknown_function":
                    throw PythonBridgeError.unknownFunction(function)
                case "not_started":
                    throw PythonBridgeError.notStarted
                case "cancelled":
                    throw PythonBridgeError.cancelled
                default:
                    throw PythonBridgeError.remoteError(code: code, message: message)
                }
            }
            if let inner = dict["data"] {
                return inner
            }
        }
        return obj
    }

    static func unwrapDictionary(_ raw: String, function: String) throws -> [String: Any] {
        let value = try unwrapAny(raw, function: function)
        guard let dict = value as? [String: Any] else {
            throw PythonBridgeError.decodingFailed("\(function): expected JSON object")
        }
        return dict
    }

    static func intValue(_ raw: Any?) -> Int? {
        if let v = raw as? Int { return v }
        if let v = raw as? Int64 { return Int(v) }
        if let v = raw as? Double { return Int(v) }
        if let v = raw as? String { return Int(v) }
        return nil
    }

    static func int64Value(_ raw: Any?) -> Int64? {
        if let v = raw as? Int64 { return v }
        if let v = raw as? Int { return Int64(v) }
        if let v = raw as? Double { return Int64(v) }
        if let v = raw as? String { return Int64(v) }
        return nil
    }

    static func doubleValue(_ raw: Any?) -> Double? {
        if let v = raw as? Double { return v }
        if let v = raw as? Int { return Double(v) }
        if let v = raw as? Int64 { return Double(v) }
        if let v = raw as? String { return Double(v) }
        return nil
    }

    static func boolValue(_ raw: Any?) -> Bool? {
        if let v = raw as? Bool { return v }
        if let v = raw as? Int { return v != 0 }
        return nil
    }
}
