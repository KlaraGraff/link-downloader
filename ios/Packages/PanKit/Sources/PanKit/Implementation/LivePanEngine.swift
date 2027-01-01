import Foundation

/// Configuration for `LivePanEngine`.
public struct LivePanEngineConfiguration: Sendable {
    public let dataDir: String
    public let downloadDir: String
    public let appVersion: String
    public let keyHexProvider: @Sendable () -> String
    public let fastRequestTimeout: Duration
    public let defaultRequestTimeout: Duration
    public let longRequestTimeout: Duration
    public let coalesceInterval: Duration
    public let restartDelay: Duration
    public let maxRestarts: Int

    public init(
        dataDir: String,
        downloadDir: String,
        appVersion: String = "2.8.1",
        keyHex: String = "",
        fastRequestTimeout: Duration = .seconds(5),
        defaultRequestTimeout: Duration = .seconds(30),
        longRequestTimeout: Duration = .seconds(300),
        coalesceInterval: Duration = .milliseconds(250),
        restartDelay: Duration = .milliseconds(1500),
        maxRestarts: Int = 3
    ) {
        self.dataDir = dataDir
        self.downloadDir = downloadDir
        self.appVersion = appVersion
        self.keyHexProvider = { keyHex }
        self.fastRequestTimeout = fastRequestTimeout
        self.defaultRequestTimeout = defaultRequestTimeout
        self.longRequestTimeout = longRequestTimeout
        self.coalesceInterval = coalesceInterval
        self.restartDelay = restartDelay
        self.maxRestarts = maxRestarts
    }

    public init(
        dataDir: String,
        downloadDir: String,
        appVersion: String = "2.8.1",
        keyHexProvider: @escaping @Sendable () -> String,
        fastRequestTimeout: Duration = .seconds(5),
        defaultRequestTimeout: Duration = .seconds(30),
        longRequestTimeout: Duration = .seconds(300),
        coalesceInterval: Duration = .milliseconds(250),
        restartDelay: Duration = .milliseconds(1500),
        maxRestarts: Int = 3
    ) {
        self.dataDir = dataDir
        self.downloadDir = downloadDir
        self.appVersion = appVersion
        self.keyHexProvider = keyHexProvider
        self.fastRequestTimeout = fastRequestTimeout
        self.defaultRequestTimeout = defaultRequestTimeout
        self.longRequestTimeout = longRequestTimeout
        self.coalesceInterval = coalesceInterval
        self.restartDelay = restartDelay
        self.maxRestarts = maxRestarts
    }
}

/// Production JSON-RPC client for Go `pan-engine` / `panmobile` (PLAN.md §5.2 / §15.5).
///
/// Threading contract:
/// - `onLine` arrives on Go's reader goroutine and immediately dispatches to `parseQueue` (serial `.utility`),
///   returning without blocking Go.
/// - JSON decoding runs exclusively on `parseQueue` and yields parsed messages into a FIFO `AsyncStream`
///   consumed by this actor.
/// - `progress` and `tasks` events are coalesced to ≤ 4 Hz (default 250 ms window) before broadcasting to subscribers.
public actor LivePanEngine: PanEngine {
    private struct PendingRequest {
        let method: String
        let continuation: CheckedContinuation<Data?, any Error>
        let timeoutTask: Task<Void, Never>?
    }

    private let transport: any PanBinaryTransport
    private let config: LivePanEngineConfiguration
    private let parseQueue = DispatchQueue(
        label: "io.github.klaragraff.linkdownloader.pankit.parse",
        qos: .utility
    )
    private let clock = ContinuousClock()

    // Lifecycle & restart state
    private var started = false
    private var alive = false
    private var wasEverAliveInRun = false
    private var stopping = false
    private var restartCount = 0
    private var didEmitFatalForSession = false
    private var restartTask: Task<Void, Never>?
    private var sessionGeneration: UInt64 = 0

    // Preserved Go config metadata
    private var lastMaxAutoRetries: Int = 3

    // Ordered line pipeline (parseQueue -> actor)
    private var lineContinuation: AsyncStream<(UInt64, ParsedEngineLine)>.Continuation?
    private var lineConsumerTask: Task<Void, Never>?

    // Request ID table
    private var nextRequestID: Int64 = 1
    private var inflight: [Int64: PendingRequest] = [:]

    // Event subscribers
    private var subscribers: [UUID: AsyncStream<PanEngineEvent>.Continuation] = [:]

    // 4 Hz coalescing state for `tasks`
    private var lastTasksFlush: ContinuousClock.Instant?
    private var pendingTasksByID: [String: PanTask] = [:]
    private var pendingTaskOrder: [String] = []
    private var pendingRemovedSet: Set<String> = []
    private var pendingRemovedOrder: [String] = []
    private var tasksFlushTask: Task<Void, Never>?
    private var knownTaskSpeeds: [String: Int64] = [:]

    // 4 Hz coalescing state for `progress`
    private var lastProgressFlush: ContinuousClock.Instant?
    private var pendingProgress: (totalSpeed: Int64, items: [PanProgressUpdate])?
    private var progressFlushTask: Task<Void, Never>?

    // 4 Hz coalescing state for `addProgress`, `listProgress`, and `tgScanProgress`
    private var lastAddProgressFlush: ContinuousClock.Instant?
    private var pendingAddProgressByKey: [String: PanAddProgress] = [:]
    private var pendingAddProgressOrder: [String] = []
    private var addProgressFlushTask: Task<Void, Never>?

    private var lastListProgressFlush: ContinuousClock.Instant?
    private var pendingListProgressByKey: [String: PanListProgress] = [:]
    private var pendingListProgressOrder: [String] = []
    private var listProgressFlushTask: Task<Void, Never>?

    private var lastTGScanProgressFlush: ContinuousClock.Instant?
    private var pendingTGScanProgressByKey: [String: TelegramScanProgress] = [:]
    private var pendingTGScanProgressOrder: [String] = []
    private var tgScanProgressFlushTask: Task<Void, Never>?

    public init(
        transport: any PanBinaryTransport = GomobilePanTransport(),
        configuration: LivePanEngineConfiguration
    ) {
        self.transport = transport
        self.config = configuration
    }

    deinit {
        lineConsumerTask?.cancel()
        lineContinuation?.finish()
        restartTask?.cancel()
        tasksFlushTask?.cancel()
        progressFlushTask?.cancel()
        addProgressFlushTask?.cancel()
        listProgressFlushTask?.cancel()
        tgScanProgressFlushTask?.cancel()
        for cont in subscribers.values {
            cont.finish()
        }
    }

    public var isRunning: Bool {
        started && !stopping
    }

    public var currentRestartCount: Int {
        restartCount
    }

    // MARK: - Lifecycle & Events

    public func start() async throws {
        if started && !stopping {
            return
        }
        stopping = false
        restartTask?.cancel()
        restartTask = nil
        restartCount = 0
        wasEverAliveInRun = false
        ensureLineConsumer()
        try startTransportForNewSession()
    }

    public func stop() async {
        stopping = true
        restartTask?.cancel()
        restartTask = nil
        tasksFlushTask?.cancel()
        tasksFlushTask = nil
        progressFlushTask?.cancel()
        progressFlushTask = nil
        addProgressFlushTask?.cancel()
        addProgressFlushTask = nil
        listProgressFlushTask?.cancel()
        listProgressFlushTask = nil
        tgScanProgressFlushTask?.cancel()
        tgScanProgressFlushTask = nil
        clearPendingCoalescedEvents()

        let wasStarted = started
        started = false
        alive = false
        wasEverAliveInRun = false
        sessionGeneration &+= 1

        failAllInflight(with: PanEngineError.cancelled)

        if wasStarted {
            if let shutdownLine = try? PanWireParser.encodeRequest(id: 0, method: "shutdown", params: WireEmptyParams()) {
                try? transport.send(line: shutdownLine)
            }
            transport.stop()
        }
    }

    public func ping() async throws -> String {
        let data = try await callRPC(method: "ping", params: WireEmptyParams(), timeout: config.fastRequestTimeout)
        return try PanWireParser.decodeResult(String.self, from: data, method: "ping")
    }

    public func events() async -> AsyncStream<PanEngineEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id: id) }
            }
        }
    }

    public func cancelRequest(_ requestID: Int64) async {
        if let pending = inflight.removeValue(forKey: requestID) {
            pending.timeoutTask?.cancel()
            pending.continuation.resume(throwing: PanEngineError.cancelled)
        }
        sendCancelNotification(requestID: requestID)
    }

    /// Cancels an in-flight Go request while keeping its Swift continuation open so partial results
    /// (such as Telegram channel scan items collected so far) are still returned (mirrors `PanEngine.kt.interrupt`).
    public func interruptRequest(_ requestID: Int64) async {
        sendCancelNotification(requestID: requestID)
    }

    // MARK: - Detection & Share Browsing

    public func detect(text: String) async -> PanDetectResult? {
        guard let first = await detectAll(text: text).first else { return nil }
        return PanDetectResult(
            provider: first.provider,
            normalizedURL: first.url,
            extractionCode: first.pwd.isEmpty ? nil : first.pwd,
            link: first
        )
    }

    public func detectAll(text: String) async -> [PanLink] {
        guard started && !stopping else { return [] }
        struct Params: Encodable { let text: String }
        do {
            let data = try await callRPC(method: "detect", params: Params(text: text), timeout: config.fastRequestTimeout)
            let wire = try PanWireParser.decodeResult(WireDetectResult.self, from: data, method: "detect")
            return (wire.shares ?? []).filter { !isProviderWithoutScreens($0.provider) }.map { $0.toDomain() }
        } catch {
            return []
        }
    }

    public func openShare(link: PanLink, password: String?) async throws -> PanOpenShareResult {
        struct Params: Encodable {
            let link: WirePanLink
            let pwd: String
        }
        let resolvedPwd = password ?? link.pwd
        let data = try await callRPC(
            method: "openShare",
            params: Params(link: WirePanLink(from: link), pwd: resolvedPwd),
            timeout: config.longRequestTimeout
        )
        let wire = try PanWireParser.decodeResult(WireOpenShareResult.self, from: data, method: "openShare")
        return wire.toDomain()
    }

    public func listShare(url: String, code: String?) async throws -> [PanShareEntry] {
        guard let detected = await detect(text: url) else {
            throw PanEngineError.rpcError(method: "listShare", message: "无法识别该网盘分享链接")
        }
        let opened = try await openShare(link: detected.link, password: code ?? detected.extractionCode)
        if !opened.sessionID.isEmpty {
            await closeShare(sessionID: opened.sessionID)
        }
        return opened.entries
    }

    public func listDir(sessionID: String, dirID: String) async throws -> [PanShareEntry] {
        struct Params: Encodable {
            let sessionId: String
            let dirId: String
        }
        let data = try await callRPC(
            method: "listDir",
            params: Params(sessionId: sessionID, dirId: dirID),
            timeout: config.longRequestTimeout
        )
        guard let data else { return [] }
        let wire = try PanWireParser.decodeResult([WireShareEntry].self, from: data, method: "listDir")
        return wire.map { $0.toDomain() }
    }

    public func listTree(sessionID: String, ids: [String]) async throws -> PanShareTree {
        struct Params: Encodable {
            let sessionId: String
            let ids: [String]
        }
        let data = try await callRPC(
            method: "listTree",
            params: Params(sessionId: sessionID, ids: ids),
            timeout: config.longRequestTimeout
        )
        let tree = try PanWireParser.decodeResult(WireTreeResult.self, from: data, method: "listTree")
        return PanShareTree(
            folders: (tree.dirs ?? [:]).mapValues { $0.map { $0.toDomain() } },
            hasFailures: (tree.failed ?? 0) > 0,
            isTruncated: tree.truncated ?? false
        )
    }

    public func addShareTasks(sessionID: String, entries: [PanShareEntry], saveDir: String) async throws -> PanAddTasksResult {
        struct Params: Encodable {
            let sessionId: String
            let entries: [WireShareEntry]
            let saveDir: String
        }
        let data = try await callRPC(
            method: "addShareTasks",
            params: Params(sessionId: sessionID, entries: entries.map(WireShareEntry.init), saveDir: saveDir),
            timeout: config.longRequestTimeout
        )
        let wire = try PanWireParser.decodeResult(WireAddTasksResult.self, from: data, method: "addShareTasks")
        return wire.toDomain()
    }

    public func closeShare(sessionID: String) async {
        guard started && !stopping else { return }
        struct Params: Encodable { let sessionId: String }
        _ = try? await callRPC(
            method: "closeShare",
            params: Params(sessionId: sessionID),
            timeout: config.fastRequestTimeout
        )
    }

    public func downloadNote(sessionID: String) async throws -> String {
        struct Params: Encodable { let sessionId: String }
        let data = try await callRPC(
            method: "downloadNote",
            params: Params(sessionId: sessionID),
            timeout: config.defaultRequestTimeout
        )
        guard let data else { return "" }
        return try PanWireParser.decodeResult(String.self, from: data, method: "downloadNote")
    }

    public func stageNote(sessionID: String, sizes: [Int64], folders: Int) async throws -> PanStageNote {
        struct Params: Encodable {
            let sessionId: String
            let sizes: [Int64]
            let folders: Int
        }
        let data = try await callRPC(
            method: "stageNote",
            params: Params(sessionId: sessionID, sizes: sizes, folders: folders),
            timeout: config.defaultRequestTimeout
        )
        guard let data else { return PanStageNote() }
        let wire = try PanWireParser.decodeResult(WireStageNote.self, from: data, method: "stageNote")
        return wire.toDomain()
    }

    // MARK: - Accounts & Captcha

    public func accounts() async throws -> [PanAccount] {
        let data = try await callRPC(method: "accounts", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
        guard let data else { return [] }
        let wire = try PanWireParser.decodeResult([WireAccountView].self, from: data, method: "accounts")
        return wire.filter { !isProviderWithoutScreens($0.provider) }.map { $0.toDomain() }
    }

    public func startQRLogin(provider: PanProvider) async throws -> PanQRLogin {
        struct Params: Encodable { let provider: String }
        let data = try await callRPC(
            method: "startQR",
            params: Params(provider: provider.rawValue),
            timeout: config.defaultRequestTimeout
        )
        let wire = try PanWireParser.decodeResult(WireQRLogin.self, from: data, method: "startQR")
        return wire.toDomain()
    }

    public func pollQRLogin(provider: PanProvider, qrID: String) async throws -> PanQRPollResult {
        struct Params: Encodable {
            let provider: String
            let qrId: String
        }
        let data = try await callRPC(
            method: "pollQR",
            params: Params(provider: provider.rawValue, qrId: qrID),
            timeout: config.defaultRequestTimeout * 2 // Baidu may take 30 s to answer; 60 s as on the Mac and Android
        )
        let wire = try PanWireParser.decodeResult(WireQRPollResult.self, from: data, method: "pollQR")
        return wire.toDomain()
    }

    public func loginWithToken(provider: PanProvider, token: String) async throws -> PanAccount {
        struct Params: Encodable {
            let provider: String
            let token: String
        }
        let data = try await callRPC(
            method: "loginToken",
            params: Params(provider: provider.rawValue, token: token),
            timeout: config.defaultRequestTimeout
        )
        let wire = try PanWireParser.decodeResult(WireAccountView.self, from: data, method: "loginToken")
        return wire.toDomain()
    }

    public func refreshAccount(provider: PanProvider, force: Bool) async throws -> PanAccount {
        struct Params: Encodable {
            let provider: String
            let force: Bool
        }
        let data = try await callRPC(
            method: "refreshAccount",
            params: Params(provider: provider.rawValue, force: force),
            timeout: config.defaultRequestTimeout
        )
        let wire = try PanWireParser.decodeResult(WireAccountView.self, from: data, method: "refreshAccount")
        return wire.toDomain()
    }

    public func logout(provider: PanProvider) async throws {
        struct Params: Encodable { let provider: String }
        _ = try await callRPC(
            method: "logout",
            params: Params(provider: provider.rawValue),
            timeout: config.defaultRequestTimeout
        )
    }

    public func pendingCaptchas() async throws -> [PanCaptchaChallenge] {
        let data = try await callRPC(method: "pendingCaptchas", params: WireEmptyParams(), timeout: config.fastRequestTimeout)
        guard let data else { return [] }
        let wire = try PanWireParser.decodeResult([WireCaptchaView].self, from: data, method: "pendingCaptchas")
        return wire.map { $0.toDomain() }
    }

    public func submitCaptcha(id: String, code: String) async throws {
        struct Params: Encodable {
            let id: String
            let code: String
        }
        _ = try await callRPC(
            method: "submitCaptcha",
            params: Params(id: id, code: code),
            timeout: config.defaultRequestTimeout
        )
    }

    public func cancelCaptcha(id: String) async throws {
        struct Params: Encodable { let id: String }
        _ = try await callRPC(
            method: "cancelCaptcha",
            params: Params(id: id),
            timeout: config.defaultRequestTimeout
        )
    }

    public func refreshCaptcha(id: String) async throws {
        struct Params: Encodable { let id: String }
        _ = try await callRPC(
            method: "refreshCaptcha",
            params: Params(id: id),
            timeout: config.defaultRequestTimeout
        )
    }

    // MARK: - Queue & Settings

    public func listTasks() async throws -> [PanTask] {
        let data = try await callRPC(method: "listTasks", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
        guard let data else { return [] }
        let wire = try PanWireParser.decodeResult([WireTaskView].self, from: data, method: "listTasks")
        let tasks = wire.map { $0.toDomain() }
        for task in tasks {
            knownTaskSpeeds[task.id] = task.speedBytesPerSecond
        }
        return tasks
    }

    public func pause(taskID: String) async throws {
        struct Params: Encodable { let id: String }
        _ = try await callRPC(method: "pause", params: Params(id: taskID), timeout: config.defaultRequestTimeout)
    }

    public func resume(taskID: String) async throws {
        struct Params: Encodable { let id: String }
        _ = try await callRPC(method: "resume", params: Params(id: taskID), timeout: config.defaultRequestTimeout)
    }

    public func pauseMany(taskIDs: [String]) async throws {
        struct Params: Encodable { let ids: [String] }
        _ = try await callRPC(method: "pauseMany", params: Params(ids: taskIDs), timeout: config.defaultRequestTimeout)
    }

    public func resumeMany(taskIDs: [String]) async throws {
        struct Params: Encodable { let ids: [String] }
        _ = try await callRPC(method: "resumeMany", params: Params(ids: taskIDs), timeout: config.defaultRequestTimeout)
    }

    public func removeMany(taskIDs: [String], deleteFile: Bool) async throws {
        struct Params: Encodable {
            let ids: [String]
            let deleteFile: Bool
        }
        _ = try await callRPC(
            method: "removeMany",
            params: Params(ids: taskIDs, deleteFile: deleteFile),
            timeout: config.defaultRequestTimeout
        )
    }

    public func pauseForSystem() async throws -> [String] {
        let data = try await callRPC(method: "pauseForSystem", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
        return try PanWireParser.decodeResult([String].self, from: data, method: "pauseForSystem")
    }

    public func resumeSystemPaused() async throws {
        _ = try await callRPC(method: "resumeSystemPaused", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
    }

    public func pauseAll() async throws {
        _ = try await callRPC(method: "pauseAll", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
    }

    public func resumeAll() async throws {
        _ = try await callRPC(method: "resumeAll", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
    }

    public func clearCompleted() async throws {
        _ = try await callRPC(method: "clearCompleted", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
    }

    public func retryFailed() async throws -> Int {
        let data = try await callRPC(method: "retryFailed", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
        guard let data else { return 0 }
        return try PanWireParser.decodeResult(Int.self, from: data, method: "retryFailed")
    }

    public func getSettings() async throws -> PanEngineSettings {
        let data = try await callRPC(method: "getSettings", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
        let wire = try PanWireParser.decodeResult(WireEngineSettings.self, from: data, method: "getSettings")
        if let retries = wire.maxAutoRetries {
            lastMaxAutoRetries = retries
        }
        return wire.toDomain()
    }

    public func saveSettings(_ settings: PanEngineSettings) async throws -> PanEngineSettings {
        struct Params: Encodable { let settings: WireEngineSettings }
        let payload = WireEngineSettings(from: settings, maxAutoRetries: lastMaxAutoRetries)
        let data = try await callRPC(
            method: "saveSettings",
            params: Params(settings: payload),
            timeout: config.defaultRequestTimeout
        )
        let wire = try PanWireParser.decodeResult(WireEngineSettings.self, from: data, method: "saveSettings")
        if let retries = wire.maxAutoRetries {
            lastMaxAutoRetries = retries
        }
        return wire.toDomain()
    }

    // MARK: - Telegram

    public func tgStatus() async throws -> TelegramStatus {
        let data = try await callRPC(method: "tgStatus", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
        let wire = try PanWireParser.decodeResult(WireTelegramStatus.self, from: data, method: "tgStatus")
        return wire.toDomain()
    }

    public func tgConfig(proxy: String) async throws {
        struct Params: Encodable { let proxy: String }
        _ = try await callRPC(method: "tgConfig", params: Params(proxy: proxy), timeout: config.defaultRequestTimeout)
    }

    public func tgSetAPI(apiID: Int, apiHash: String) async throws -> TelegramStatus {
        struct Params: Encodable {
            let apiId: Int
            let apiHash: String
        }
        let data = try await callRPC(
            method: "tgSetApi",
            params: Params(apiId: apiID, apiHash: apiHash),
            timeout: config.defaultRequestTimeout
        )
        let wire = try PanWireParser.decodeResult(WireTelegramStatus.self, from: data, method: "tgSetApi")
        return wire.toDomain()
    }

    public func tgDetect(text: String) async -> [TelegramLink] {
        guard started && !stopping else { return [] }
        struct Params: Encodable { let text: String }
        do {
            let data = try await callRPC(method: "tgDetect", params: Params(text: text), timeout: config.fastRequestTimeout)
            guard let data else { return [] }
            let wire = try PanWireParser.decodeResult([WireTelegramLink].self, from: data, method: "tgDetect")
            return wire.map { $0.toDomain() }
        } catch {
            return []
        }
    }

    public func tgLoginQR() async throws -> TelegramLoginState {
        let data = try await callRPC(method: "tgLoginQR", params: WireEmptyParams(), timeout: config.longRequestTimeout)
        let wire = try PanWireParser.decodeResult(WireTelegramLoginState.self, from: data, method: "tgLoginQR")
        return wire.toDomain()
    }

    public func tgLoginState() async throws -> TelegramLoginState {
        let data = try await callRPC(method: "tgLoginState", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
        let wire = try PanWireParser.decodeResult(WireTelegramLoginState.self, from: data, method: "tgLoginState")
        return wire.toDomain()
    }

    public func tgSendCode(phone: String) async throws -> TelegramLoginState {
        struct Params: Encodable { let phone: String }
        let data = try await callRPC(
            method: "tgSendCode",
            params: Params(phone: phone),
            timeout: config.longRequestTimeout
        )
        let wire = try PanWireParser.decodeResult(WireTelegramLoginState.self, from: data, method: "tgSendCode")
        return wire.toDomain()
    }

    public func tgResendCode() async throws -> TelegramLoginState {
        let data = try await callRPC(method: "tgResendCode", params: WireEmptyParams(), timeout: config.longRequestTimeout)
        let wire = try PanWireParser.decodeResult(WireTelegramLoginState.self, from: data, method: "tgResendCode")
        return wire.toDomain()
    }

    public func tgSignIn(code: String) async throws -> TelegramStatus {
        struct Params: Encodable { let code: String }
        let data = try await callRPC(
            method: "tgSignIn",
            params: Params(code: code),
            timeout: config.longRequestTimeout
        )
        return try decodeTelegramSignInResult(from: data, method: "tgSignIn")
    }

    public func tgPassword(_ password: String) async throws -> TelegramStatus {
        struct Params: Encodable { let password: String }
        let data = try await callRPC(
            method: "tgPassword",
            params: Params(password: password),
            timeout: config.longRequestTimeout
        )
        return try decodeTelegramSignInResult(from: data, method: "tgPassword")
    }

    public func tgCancelLogin() async {
        guard started && !stopping else { return }
        _ = try? await callRPC(method: "tgCancelLogin", params: WireEmptyParams(), timeout: config.fastRequestTimeout)
    }

    public func tgLogout() async throws {
        _ = try await callRPC(method: "tgLogout", params: WireEmptyParams(), timeout: config.defaultRequestTimeout)
    }

    public func tgDialogs() async throws -> [TelegramDialog] {
        let data = try await callRPC(method: "tgDialogs", params: WireEmptyParams(), timeout: config.longRequestTimeout)
        guard let data else { return [] }
        let wire = try PanWireParser.decodeResult([WireTelegramDialog].self, from: data, method: "tgDialogs")
        return wire.map { $0.toDomain() }
    }

    public func tgOpen(url: String) async throws -> TelegramOpenResult {
        struct Params: Encodable { let url: String }
        let data = try await callRPC(
            method: "tgOpen",
            params: Params(url: url),
            timeout: config.longRequestTimeout
        )
        let wire = try PanWireParser.decodeResult(WireTelegramOpenResult.self, from: data, method: "tgOpen")
        return wire.toDomain()
    }

    public func tgScan(sessionID: String, kind: TelegramMediaKind, limit: Int) async throws -> TelegramScanResult {
        struct Params: Encodable {
            let sessionId: String
            let kind: String
            let limit: Int
        }
        let data = try await callRPC(
            method: "tgScan",
            params: Params(sessionId: sessionID, kind: kind.rawValue, limit: limit),
            timeout: max(config.longRequestTimeout, .seconds(3600)), // same as the desktop app
            keepsPartialResult: true
        )
        let wire = try PanWireParser.decodeResult(WireTelegramScanResult.self, from: data, method: "tgScan")
        return wire.toDomain()
    }

    public func tgThumbs(sessionID: String, ids: [String]) async throws -> [String: String] {
        struct Params: Encodable {
            let sessionId: String
            let ids: [String]
        }
        let data = try await callRPC(
            method: "tgThumbs",
            params: Params(sessionId: sessionID, ids: ids),
            timeout: config.defaultRequestTimeout
        )
        guard let data else { return [:] }
        return try PanWireParser.decodeResult([String: String].self, from: data, method: "tgThumbs")
    }

    public func tgDownload(sessionID: String, ids: [String], saveDir: String) async throws -> PanAddTasksResult {
        struct Params: Encodable {
            let sessionId: String
            let ids: [String]
            let saveDir: String
        }
        let data = try await callRPC(
            method: "tgDownload",
            params: Params(sessionId: sessionID, ids: ids, saveDir: saveDir),
            timeout: config.longRequestTimeout
        )
        let wire = try PanWireParser.decodeResult(WireAddTasksResult.self, from: data, method: "tgDownload")
        return wire.toDomain()
    }

    public func tgClose(sessionID: String) async {
        guard started && !stopping else { return }
        struct Params: Encodable { let sessionId: String }
        _ = try? await callRPC(
            method: "tgClose",
            params: Params(sessionId: sessionID),
            timeout: config.fastRequestTimeout
        )
    }

    // MARK: - Core RPC Transport & Ordering

    private func ensureLineConsumer() {
        guard lineConsumerTask == nil else { return }
        let (stream, continuation) = AsyncStream<(UInt64, ParsedEngineLine)>.makeStream()
        self.lineContinuation = continuation
        self.lineConsumerTask = Task { [weak self] in
            for await (gen, parsed) in stream {
                guard let self else { break }
                await self.handleParsedLine(parsed, generation: gen)
            }
        }
    }

    private func startTransportForNewSession() throws {
        sessionGeneration &+= 1
        let gen = sessionGeneration
        didEmitFatalForSession = false
        let parseQueue = self.parseQueue
        let continuation = self.lineContinuation

        do {
            try transport.start(
                dataDir: config.dataDir,
                downloadDir: config.downloadDir,
                appVersion: config.appVersion,
                keyHex: config.keyHexProvider()
            ) { line in
                // Never block Go's goroutine: hand off immediately to our dedicated serial queue.
                parseQueue.async {
                    guard let parsed = PanWireParser.parseLine(line) else { return }
                    continuation?.yield((gen, parsed))
                }
            }
            started = true
        } catch let err as PanEngineError {
            started = false
            throw err
        } catch {
            started = false
            throw PanEngineError.startupFailed(error.localizedDescription)
        }
    }

    private func allocateRequestID() -> Int64 {
        let id = nextRequestID
        nextRequestID += 1
        return id
    }

    /// `keepsPartialResult`: when the caller is cancelled, ask Go to stop but still return its answer (what it has so far).
    private func callRPC<P: Encodable>(
        method: String,
        params: P,
        timeout: Duration,
        keepsPartialResult: Bool = false
    ) async throws -> Data? {
        guard started && !stopping else {
            throw PanEngineError.notRunning
        }
        if Task.isCancelled {
            throw PanEngineError.cancelled
        }

        let requestID = allocateRequestID()
        let line: String
        do {
            line = try PanWireParser.encodeRequest(id: requestID, method: method, params: params)
        } catch let err as PanEngineError {
            throw err
        } catch {
            throw PanEngineError.transportError(error.localizedDescription)
        }

        return try await withTaskCancellationHandler {
            try await sendAndAwaitReply(id: requestID, method: method, line: line, timeout: timeout)
        } onCancel: {
            Task {
                if keepsPartialResult {
                    await self.interruptRequest(requestID)
                } else {
                    await self.cancelRequest(requestID)
                }
            }
        }
    }

    private func sendAndAwaitReply(
        id: Int64,
        method: String,
        line: String,
        timeout: Duration
    ) async throws -> Data? {
        guard started && !stopping else {
            throw PanEngineError.notRunning
        }
        if Task.isCancelled {
            throw PanEngineError.cancelled
        }

        return try await withCheckedThrowingContinuation { continuation in
            if Task.isCancelled {
                continuation.resume(throwing: PanEngineError.cancelled)
                return
            }

            let timeoutTask: Task<Void, Never>? = timeout > .zero ? Task { [weak self] in
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                await self?.expireRequest(id: id)
            } : nil

            inflight[id] = PendingRequest(
                method: method,
                continuation: continuation,
                timeoutTask: timeoutTask
            )

            do {
                try transport.send(line: line)
            } catch {
                if let pending = inflight.removeValue(forKey: id) {
                    pending.timeoutTask?.cancel()
                    let wrapped = (error as? PanEngineError) ?? PanEngineError.transportError(error.localizedDescription)
                    pending.continuation.resume(throwing: wrapped)
                }
            }
        }
    }

    private func expireRequest(id: Int64) {
        guard let pending = inflight.removeValue(forKey: id) else { return }
        pending.continuation.resume(throwing: PanEngineError.timeout)
        sendCancelNotification(requestID: id)
    }

    private func sendCancelNotification(requestID: Int64) {
        guard started && !stopping else { return }
        struct CancelParams: Encodable { let request: Int64 }
        if let line = try? PanWireParser.encodeRequest(id: 0, method: "cancel", params: CancelParams(request: requestID)) {
            try? transport.send(line: line)
        }
    }

    private func failAllInflight(with error: PanEngineError) {
        let pendingList = Array(inflight.values)
        inflight.removeAll()
        for pending in pendingList {
            pending.timeoutTask?.cancel()
            pending.continuation.resume(throwing: error)
        }
    }

    private func decodeTelegramSignInResult(from data: Data?, method: String) throws -> TelegramStatus {
        guard let data else {
            throw PanEngineError.decodingFailed("\(method) 返回空结果")
        }
        // Real Go pan-engine returns LoginState (`{"stage":"done"|"password"|"error",...}`),
        // while mocks may return TelegramStatus (`{"loggedIn":true,...}`). Support both seamlessly.
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           obj["stage"] != nil {
            let state = try PanWireParser.decodeResult(WireTelegramLoginState.self, from: data, method: method)
            if state.stage?.lowercased() == "error", let msg = state.error, !msg.isEmpty {
                throw PanEngineError.rpcError(method: method, message: msg)
            }
            return state.toTelegramStatus()
        }
        let status = try PanWireParser.decodeResult(WireTelegramStatus.self, from: data, method: method)
        return status.toDomain()
    }

    // MARK: - Incoming Line Dispatch & 4 Hz Coalescing

    private func handleParsedLine(_ parsed: ParsedEngineLine, generation: UInt64) {
        guard generation == sessionGeneration else { return }

        switch parsed {
        case let .reply(id, resultData, errorMessage):
            guard let pending = inflight.removeValue(forKey: id) else { return }
            pending.timeoutTask?.cancel()
            if let errorMessage, !errorMessage.isEmpty {
                pending.continuation.resume(throwing: PanEngineError.rpcError(method: pending.method, message: errorMessage))
            } else {
                pending.continuation.resume(returning: resultData)
            }

        case let .event(event):
            handleEvent(event)
        }
    }

    private func handleEvent(_ event: ParsedEngineEvent) {
        switch event {
        case let .ready(version, settings, maxAutoRetries):
            alive = true
            wasEverAliveInRun = true
            restartCount = 0
            didEmitFatalForSession = false
            lastMaxAutoRetries = maxAutoRetries
            broadcast(.ready(version: version, settings: settings))

        case let .tasksUpdated(updated, removedIDs):
            enqueueCoalescedTasks(updated: updated, removedIDs: removedIDs)

        case let .progress(totalSpeed, items):
            enqueueCoalescedProgress(totalSpeed: totalSpeed, items: items)

        case let .addProgress(progress):
            enqueueCoalescedAddProgress(progress)

        case let .listProgress(progress):
            enqueueCoalescedListProgress(progress)

        case let .tgScanProgress(progress):
            enqueueCoalescedTGScanProgress(progress)

        case .captchaAsked:
            broadcast(.captchaAsked)

        case let .fatal(message):
            flushAllCoalescedEvents()
            alive = false
            didEmitFatalForSession = true
            failAllInflight(with: .transportError(message))
            broadcast(.fatal(message: message))

        case let .exited(expected, reason):
            handleEngineExit(expected: expected, reason: reason)
        }
    }

    private func handleEngineExit(expected: Bool, reason: String) {
        flushAllCoalescedEvents()
        let wasAlive = alive || wasEverAliveInRun
        alive = false
        started = false
        failAllInflight(with: .notRunning)

        if stopping || expected {
            return
        }

        let errorMessage = reason.isEmpty ? "网盘解析组件意外退出" : reason
        if !didEmitFatalForSession {
            didEmitFatalForSession = true
            broadcast(.fatal(message: errorMessage))
        }

        guard wasAlive && restartCount < config.maxRestarts else {
            return
        }

        restartCount += 1
        let delay = config.restartDelay
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            await self?.performScheduledRestart()
        }
    }

    private func performScheduledRestart() {
        restartTask = nil
        guard !stopping, !started else { return }
        do {
            try startTransportForNewSession()
        } catch {
            broadcast(.fatal(message: error.localizedDescription))
        }
    }

    private func enqueueCoalescedTasks(updated: [PanTask], removedIDs: [String]) {
        for rawTask in updated {
            var task = rawTask
            if task.status == .running && task.speedBytesPerSecond == 0,
               let prevSpeed = knownTaskSpeeds[task.id], prevSpeed > 0 {
                task = PanTask(
                    id: task.id,
                    provider: task.provider,
                    name: task.name,
                    status: task.status,
                    downloadedBytes: task.downloadedBytes,
                    totalBytes: task.totalBytes,
                    saveDirectory: task.saveDirectory,
                    filePath: task.filePath,
                    phase: task.phase,
                    errorMessage: task.errorMessage,
                    speedBytesPerSecond: prevSpeed,
                    etaSeconds: task.etaSeconds,
                    connections: task.connections,
                    verified: task.verified,
                    fileCount: task.fileCount,
                    needsLogin: task.needsLogin,
                    retryAtMillis: task.retryAtMillis,
                    createdAtMillis: task.createdAtMillis,
                    finishedAtMillis: task.finishedAtMillis
                )
            } else {
                knownTaskSpeeds[task.id] = task.speedBytesPerSecond
            }

            if pendingRemovedSet.remove(task.id) != nil {
                pendingRemovedOrder.removeAll { $0 == task.id }
            }
            if pendingTasksByID[task.id] == nil {
                pendingTaskOrder.append(task.id)
            }
            pendingTasksByID[task.id] = task
        }

        for id in removedIDs {
            knownTaskSpeeds.removeValue(forKey: id)
            if pendingTasksByID.removeValue(forKey: id) != nil {
                pendingTaskOrder.removeAll { $0 == id }
            }
            if pendingRemovedSet.insert(id).inserted {
                pendingRemovedOrder.append(id)
            }
        }

        let interval = config.coalesceInterval
        let now = clock.now
        if interval <= .zero || lastTasksFlush == nil || (now - lastTasksFlush!) >= interval {
            flushPendingTasks()
        } else if tasksFlushTask == nil {
            let remaining = interval - (now - lastTasksFlush!)
            tasksFlushTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return
                }
                await self?.flushPendingTasks()
            }
        }
    }

    private func flushPendingTasks() {
        tasksFlushTask?.cancel()
        tasksFlushTask = nil
        guard !pendingTaskOrder.isEmpty || !pendingRemovedOrder.isEmpty else { return }

        let updated = pendingTaskOrder.compactMap { pendingTasksByID[$0] }
        let removed = pendingRemovedOrder
        pendingTasksByID.removeAll()
        pendingTaskOrder.removeAll()
        pendingRemovedSet.removeAll()
        pendingRemovedOrder.removeAll()
        lastTasksFlush = clock.now

        broadcast(.tasksUpdated(updated: updated, removedIDs: removed))
    }

    private func enqueueCoalescedProgress(totalSpeed: Int64, items: [PanProgressUpdate]) {
        for item in items {
            knownTaskSpeeds[item.taskID] = item.speedBytesPerSecond
        }
        pendingProgress = (totalSpeed, items)

        let interval = config.coalesceInterval
        let now = clock.now
        if interval <= .zero || lastProgressFlush == nil || (now - lastProgressFlush!) >= interval {
            flushPendingProgress()
        } else if progressFlushTask == nil {
            let remaining = interval - (now - lastProgressFlush!)
            progressFlushTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return
                }
                await self?.flushPendingProgress()
            }
        }
    }

    private func flushPendingProgress() {
        progressFlushTask?.cancel()
        progressFlushTask = nil
        guard let pending = pendingProgress else { return }
        pendingProgress = nil
        lastProgressFlush = clock.now
        broadcast(.progress(totalSpeedBytesPerSecond: pending.totalSpeed, items: pending.items))
    }

    private func enqueueCoalescedAddProgress(_ progress: PanAddProgress) {
        let key = progress.sessionID
        if pendingAddProgressByKey[key] == nil {
            pendingAddProgressOrder.append(key)
        }
        pendingAddProgressByKey[key] = progress

        let interval = config.coalesceInterval
        let now = clock.now
        if interval <= .zero || lastAddProgressFlush == nil || (now - lastAddProgressFlush!) >= interval {
            flushPendingAddProgress()
        } else if addProgressFlushTask == nil {
            let remaining = interval - (now - lastAddProgressFlush!)
            addProgressFlushTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return
                }
                await self?.flushPendingAddProgress()
            }
        }
    }

    private func flushPendingAddProgress() {
        addProgressFlushTask?.cancel()
        addProgressFlushTask = nil
        guard !pendingAddProgressOrder.isEmpty else { return }

        let items = pendingAddProgressOrder.compactMap { pendingAddProgressByKey[$0] }
        pendingAddProgressByKey.removeAll()
        pendingAddProgressOrder.removeAll()
        lastAddProgressFlush = clock.now

        for item in items {
            broadcast(.addProgress(item))
        }
    }

    private func enqueueCoalescedListProgress(_ progress: PanListProgress) {
        let key = "\(progress.sessionID)|\(progress.dirID)"
        if pendingListProgressByKey[key] == nil {
            pendingListProgressOrder.append(key)
        }
        if let existing = pendingListProgressByKey[key],
           progress.firstPageEntries.isEmpty,
           !existing.firstPageEntries.isEmpty {
            pendingListProgressByKey[key] = PanListProgress(
                sessionID: progress.sessionID,
                dirID: progress.dirID,
                loaded: progress.loaded,
                total: progress.total,
                firstPageEntries: existing.firstPageEntries
            )
        } else {
            pendingListProgressByKey[key] = progress
        }

        let interval = config.coalesceInterval
        let now = clock.now
        let isImmediate = !progress.firstPageEntries.isEmpty
            || (progress.total > 0 && progress.loaded >= progress.total)
        if interval <= .zero || isImmediate || lastListProgressFlush == nil || (now - lastListProgressFlush!) >= interval {
            flushPendingListProgress()
        } else if listProgressFlushTask == nil {
            let remaining = interval - (now - lastListProgressFlush!)
            listProgressFlushTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return
                }
                await self?.flushPendingListProgress()
            }
        }
    }

    private func flushPendingListProgress() {
        listProgressFlushTask?.cancel()
        listProgressFlushTask = nil
        guard !pendingListProgressOrder.isEmpty else { return }

        let items = pendingListProgressOrder.compactMap { pendingListProgressByKey[$0] }
        pendingListProgressByKey.removeAll()
        pendingListProgressOrder.removeAll()
        lastListProgressFlush = clock.now

        for item in items {
            broadcast(.listProgress(item))
        }
    }

    private func enqueueCoalescedTGScanProgress(_ progress: TelegramScanProgress) {
        let key = "\(progress.sessionID)|\(progress.kind)"
        if pendingTGScanProgressByKey[key] == nil {
            pendingTGScanProgressOrder.append(key)
        }
        pendingTGScanProgressByKey[key] = progress

        let interval = config.coalesceInterval
        let now = clock.now
        let isTerminal = progress.total > 0 && progress.loaded >= progress.total
        if interval <= .zero || isTerminal || lastTGScanProgressFlush == nil || (now - lastTGScanProgressFlush!) >= interval {
            flushPendingTGScanProgress()
        } else if tgScanProgressFlushTask == nil {
            let remaining = interval - (now - lastTGScanProgressFlush!)
            tgScanProgressFlushTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return
                }
                await self?.flushPendingTGScanProgress()
            }
        }
    }

    private func flushPendingTGScanProgress() {
        tgScanProgressFlushTask?.cancel()
        tgScanProgressFlushTask = nil
        guard !pendingTGScanProgressOrder.isEmpty else { return }

        let items = pendingTGScanProgressOrder.compactMap { pendingTGScanProgressByKey[$0] }
        pendingTGScanProgressByKey.removeAll()
        pendingTGScanProgressOrder.removeAll()
        lastTGScanProgressFlush = clock.now

        for item in items {
            broadcast(.tgScanProgress(item))
        }
    }

    private func flushAllCoalescedEvents() {
        flushPendingTasks()
        flushPendingProgress()
        flushPendingAddProgress()
        flushPendingListProgress()
        flushPendingTGScanProgress()
    }

    private func clearPendingCoalescedEvents() {
        pendingTasksByID.removeAll()
        pendingTaskOrder.removeAll()
        pendingRemovedSet.removeAll()
        pendingRemovedOrder.removeAll()
        pendingProgress = nil
        pendingAddProgressByKey.removeAll()
        pendingAddProgressOrder.removeAll()
        pendingListProgressByKey.removeAll()
        pendingListProgressOrder.removeAll()
        pendingTGScanProgressByKey.removeAll()
        pendingTGScanProgressOrder.removeAll()
    }

    private func removeSubscriber(id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private func broadcast(_ event: PanEngineEvent) {
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }
}
