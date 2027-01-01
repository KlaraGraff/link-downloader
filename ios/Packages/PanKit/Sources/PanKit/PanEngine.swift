import Foundation

// MARK: - Low-Level Go Binary Transport (PLAN.md §5.2 / §15.5)

/// Seam wrapping gomobile `panmobile.Start/Send/Stop` (or fallback C archive) so `PanKit` tests run without `Pan.xcframework`.
public protocol PanBinaryTransport: Sendable {
    func start(
        dataDir: String,
        downloadDir: String,
        appVersion: String,
        keyHex: String,
        onLine: @escaping @Sendable (String) -> Void
    ) throws
    func send(line: String) throws
    func stop()
}

// MARK: - Go Pan Engine JSON-RPC Client Protocol (PLAN.md §3 / §4 / §5.2 / §15.5)

public protocol PanEngine: Sendable {
    // Lifecycle & Events
    func start() async throws
    func stop() async
    func ping() async throws -> String
    func events() async -> AsyncStream<PanEngineEvent>
    func cancelRequest(_ requestID: Int64) async

    // Detection & Share Browsing
    func detect(text: String) async -> PanDetectResult?
    func detectAll(text: String) async -> [PanLink]
    func openShare(link: PanLink, password: String?) async throws -> PanOpenShareResult
    func listShare(url: String, code: String?) async throws -> [PanShareEntry]
    func listDir(sessionID: String, dirID: String) async throws -> [PanShareEntry]
    /// The entries of every folder below `ids` (and of `ids`), by folder id. Folders that could not be read are missing.
    func listTree(sessionID: String, ids: [String]) async throws -> [String: [PanShareEntry]]
    func addShareTasks(sessionID: String, entries: [PanShareEntry], saveDir: String) async throws -> PanAddTasksResult
    func closeShare(sessionID: String) async
    func downloadNote(sessionID: String) async throws -> String
    func stageNote(sessionID: String, sizes: [Int64], folders: Int) async throws -> PanStageNote

    // Accounts & Captcha
    func accounts() async throws -> [PanAccount]
    func startQRLogin(provider: PanProvider) async throws -> PanQRLogin
    func pollQRLogin(provider: PanProvider, qrID: String) async throws -> PanQRPollResult
    func loginWithToken(provider: PanProvider, token: String) async throws -> PanAccount
    func refreshAccount(provider: PanProvider, force: Bool) async throws -> PanAccount
    func logout(provider: PanProvider) async throws
    func pendingCaptchas() async throws -> [PanCaptchaChallenge]
    func submitCaptcha(id: String, code: String) async throws
    func cancelCaptcha(id: String) async throws
    func refreshCaptcha(id: String) async throws

    // Queue & Settings
    func listTasks() async throws -> [PanTask]
    func pause(taskID: String) async throws
    func resume(taskID: String) async throws
    func pauseMany(taskIDs: [String]) async throws
    func resumeMany(taskIDs: [String]) async throws
    func removeMany(taskIDs: [String], deleteFile: Bool) async throws
    func pauseForSystem() async throws -> [String]
    func resumeSystemPaused() async throws
    func pauseAll() async throws
    func resumeAll() async throws
    func clearCompleted() async throws
    func retryFailed() async throws -> Int
    func getSettings() async throws -> PanEngineSettings
    func saveSettings(_ settings: PanEngineSettings) async throws -> PanEngineSettings

    // Telegram
    func tgStatus() async throws -> TelegramStatus
    func tgConfig(proxy: String) async throws
    func tgSetAPI(apiID: Int, apiHash: String) async throws -> TelegramStatus
    func tgDetect(text: String) async -> [TelegramLink]
    func tgLoginQR() async throws -> TelegramLoginState
    func tgLoginState() async throws -> TelegramLoginState
    func tgSendCode(phone: String) async throws -> TelegramLoginState
    func tgResendCode() async throws -> TelegramLoginState
    func tgSignIn(code: String) async throws -> TelegramStatus
    func tgPassword(_ password: String) async throws -> TelegramStatus
    func tgCancelLogin() async
    func tgLogout() async throws
    func tgDialogs() async throws -> [TelegramDialog]
    func tgOpen(url: String) async throws -> TelegramOpenResult
    func tgScan(sessionID: String, kind: TelegramMediaKind, limit: Int) async throws -> TelegramScanResult
    func tgThumbs(sessionID: String, ids: [String]) async throws -> [String: String]
    func tgDownload(sessionID: String, ids: [String], saveDir: String) async throws -> PanAddTasksResult
    func tgClose(sessionID: String) async
}

// MARK: - Fake / Stub Implementations

public final class FakePanBinaryTransport: PanBinaryTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var onLine: (@Sendable (String) -> Void)?
    public private(set) var sentLines: [String] = []

    public init() {}

    public func start(
        dataDir: String,
        downloadDir: String,
        appVersion: String,
        keyHex: String,
        onLine: @escaping @Sendable (String) -> Void
    ) throws {
        lock.lock()
        started = true
        self.onLine = onLine
        lock.unlock()
        onLine("{\"event\":\"ready\",\"data\":{\"version\":\"1.1.0-stub\",\"settings\":{}}}")
    }

    public func send(line: String) throws {
        lock.lock()
        guard started else {
            lock.unlock()
            throw PanEngineError.notRunning
        }
        sentLines.append(line)
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        started = false
        onLine = nil
        lock.unlock()
    }

    public func emitLine(_ line: String) {
        lock.lock()
        let handler = onLine
        lock.unlock()
        handler?(line)
    }
}

public actor FakePanEngine: PanEngine {
    private var running = false
    private var systemPaused = Set<String>()
    private var tasks: [PanTask]
    private var settings = PanEngineSettings()
    private var tgUserStatus = TelegramStatus()
    private var continuations: [UUID: AsyncStream<PanEngineEvent>.Continuation] = [:]

    public init(initialTasks: [PanTask] = []) {
        self.tasks = initialTasks
    }

    public var isRunning: Bool {
        running
    }

    public func start() async throws {
        running = true
        broadcast(.ready(version: "1.1.0-stub", settings: settings))
    }

    public func stop() async {
        running = false
    }

    public func ping() async throws -> String {
        guard running else { throw PanEngineError.notRunning }
        return "1.1.0-stub"
    }

    public func events() async -> AsyncStream<PanEngineEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    public func cancelRequest(_ requestID: Int64) async {}

    // MARK: Detection & Shares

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
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.contains("pan.baidu.com") {
            return [PanLink(provider: .baidu, url: trimmed, id: "stub-baidu")]
        }
        if lower.contains("pan.quark.cn") {
            return [PanLink(provider: .quark, url: trimmed, id: "stub-quark")]
        }
        if lower.contains("123pan.com") || lower.contains("123684.com") {
            return [PanLink(provider: .cloud123, url: trimmed, id: "stub-123")]
        }
        if lower.contains("mega.nz") {
            return [PanLink(provider: .mega, url: trimmed, id: "stub-mega")]
        }
        if lower.contains("mypikpak.com") {
            return [PanLink(provider: .pikpak, url: trimmed, id: "stub-pikpak")]
        }
        if lower.hasPrefix("magnet:?") {
            return [PanLink(provider: .torrent, url: trimmed, id: "stub-magnet")]
        }
        if lower.contains("t.me/") {
            return [PanLink(provider: .telegram, url: trimmed, id: "stub-tg")]
        }
        return []
    }

    public func openShare(link: PanLink, password: String?) async throws -> PanOpenShareResult {
        PanOpenShareResult(
            sessionID: "stub-session-\(UUID().uuidString.prefix(8))",
            provider: link.provider,
            title: "示例分享（\(link.provider.displayName)）",
            entries: [
                PanShareEntry(id: "sample-1", name: "示例文件.mp4", isDirectory: false, sizeBytes: 128_000_000),
                PanShareEntry(id: "sample-dir", name: "示例目录", isDirectory: true, sizeBytes: -1)
            ]
        )
    }

    public func listShare(url: String, code: String?) async throws -> [PanShareEntry] {
        [
            PanShareEntry(id: "sample-1", name: "示例文件.mp4", isDirectory: false, sizeBytes: 128_000_000)
        ]
    }

    public func listDir(sessionID: String, dirID: String) async throws -> [PanShareEntry] {
        [
            PanShareEntry(id: "\(dirID)-child-1", name: "子目录文件.mkv", isDirectory: false, sizeBytes: 64_000_000)
        ]
    }

    public func listTree(sessionID: String, ids: [String]) async throws -> [String: [PanShareEntry]] {
        guard let id = ids.first else { return [:] }
        return [id: try await listDir(sessionID: sessionID, dirID: id)]
    }

    public func addShareTasks(sessionID: String, entries: [PanShareEntry], saveDir: String) async throws -> PanAddTasksResult {
        let added = entries.filter { !$0.isDirectory }.map { entry in
            PanTask(
                id: "pan-\(UUID().uuidString.prefix(8))",
                provider: .quark,
                name: entry.name,
                status: .queued,
                downloadedBytes: 0,
                totalBytes: entry.sizeBytes,
                saveDirectory: saveDir
            )
        }
        tasks.insert(contentsOf: added, at: 0)
        broadcast(.tasksUpdated(updated: added, removedIDs: []))
        return PanAddTasksResult(added: added)
    }

    public func closeShare(sessionID: String) async {}

    public func downloadNote(sessionID: String) async throws -> String { "" }

    public func stageNote(sessionID: String, sizes: [Int64], folders: Int) async throws -> PanStageNote {
        PanStageNote()
    }

    // MARK: Accounts & Captcha

    public func accounts() async throws -> [PanAccount] {
        [
            PanAccount(provider: .baidu, note: "用百度网盘 App 扫码登录"),
            PanAccount(provider: .quark, note: "用夸克 App 扫码登录"),
            PanAccount(provider: .cloud123, note: "支持 123云盘或微信扫码登录"),
            PanAccount(provider: .mega, canLogin: false, note: "Mega 分享无需登录"),
            PanAccount(provider: .pikpak, note: "在浏览器里授权登录")
        ]
    }

    public func startQRLogin(provider: PanProvider) async throws -> PanQRLogin {
        PanQRLogin(id: "qr-\(provider.rawValue)", imageDataURI: "", hint: "请使用 \(provider.displayName) App 扫码")
    }

    public func pollQRLogin(provider: PanProvider, qrID: String) async throws -> PanQRPollResult {
        PanQRPollResult(status: .waiting, message: "等待扫码")
    }

    public func loginWithToken(provider: PanProvider, token: String) async throws -> PanAccount {
        PanAccount(provider: provider, loggedIn: true, checked: true, nickname: "预览账号")
    }

    public func refreshAccount(provider: PanProvider, force: Bool) async throws -> PanAccount {
        PanAccount(provider: provider, loggedIn: false, checked: true)
    }

    public func logout(provider: PanProvider) async throws {}

    public func pendingCaptchas() async throws -> [PanCaptchaChallenge] { [] }
    public func submitCaptcha(id: String, code: String) async throws {}
    public func cancelCaptcha(id: String) async throws {}
    public func refreshCaptcha(id: String) async throws {}

    // MARK: Queue & Settings

    public func listTasks() async throws -> [PanTask] {
        tasks
    }

    public func pause(taskID: String) async throws {
        try await pauseMany(taskIDs: [taskID])
    }

    public func resume(taskID: String) async throws {
        try await resumeMany(taskIDs: [taskID])
    }

    public func pauseMany(taskIDs: [String]) async throws {
        systemPaused.subtract(taskIDs)
        let set = Set(taskIDs)
        tasks = tasks.map { task in
            guard set.contains(task.id), task.isActive else { return task }
            return clone(task, status: .paused)
        }
        broadcast(.tasksUpdated(updated: tasks.filter { set.contains($0.id) }, removedIDs: []))
    }

    public func resumeMany(taskIDs: [String]) async throws {
        systemPaused.subtract(taskIDs)
        let set = Set(taskIDs)
        tasks = tasks.map { task in
            guard set.contains(task.id), task.status == .paused || task.status == .failed else { return task }
            return clone(task, status: .running)
        }
        broadcast(.tasksUpdated(updated: tasks.filter { set.contains($0.id) }, removedIDs: []))
    }

    public func removeMany(taskIDs: [String], deleteFile: Bool) async throws {
        systemPaused.subtract(taskIDs)
        let set = Set(taskIDs)
        tasks.removeAll { set.contains($0.id) }
        broadcast(.tasksUpdated(updated: [], removedIDs: taskIDs))
    }

    public func pauseForSystem() async throws -> [String] {
        let ids = tasks.filter(\.isActive).map(\.id)
        try await pauseMany(taskIDs: ids)
        systemPaused.formUnion(ids)
        return ids
    }

    public func resumeSystemPaused() async throws {
        let ids = tasks.filter { systemPaused.contains($0.id) && $0.status == .paused }.map(\.id)
        systemPaused.removeAll()
        try await resumeMany(taskIDs: ids)
    }

    public func pauseAll() async throws {
        systemPaused.removeAll()
        tasks = tasks.map { $0.isActive ? clone($0, status: .paused) : $0 }
        broadcast(.tasksUpdated(updated: tasks, removedIDs: []))
    }

    public func resumeAll() async throws {
        systemPaused.removeAll()
        tasks = tasks.map { $0.status == .paused ? clone($0, status: .running) : $0 }
        broadcast(.tasksUpdated(updated: tasks, removedIDs: []))
    }

    public func clearCompleted() async throws {
        let removed = tasks.filter { $0.status == .completed }.map(\.id)
        tasks.removeAll { $0.status == .completed }
        broadcast(.tasksUpdated(updated: [], removedIDs: removed))
    }

    public func retryFailed() async throws -> Int {
        var count = 0
        tasks = tasks.map { task in
            guard task.status == .failed else { return task }
            count += 1
            return clone(task, status: .queued)
        }
        if count > 0 { broadcast(.tasksUpdated(updated: tasks, removedIDs: [])) }
        return count
    }

    public func getSettings() async throws -> PanEngineSettings {
        settings
    }

    public func saveSettings(_ settings: PanEngineSettings) async throws -> PanEngineSettings {
        self.settings = settings
        return settings
    }

    // MARK: Telegram

    public func tgStatus() async throws -> TelegramStatus { tgUserStatus }

    public func tgConfig(proxy: String) async throws {
        settings.proxyURL = proxy
    }

    public func tgSetAPI(apiID: Int, apiHash: String) async throws -> TelegramStatus {
        tgUserStatus = TelegramStatus(hasAPI: apiID > 0, customAPI: apiID > 0, apiID: apiID, loggedIn: false)
        return tgUserStatus
    }

    public func tgDetect(text: String) async -> [TelegramLink] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().contains("t.me/") else { return [] }
        return [TelegramLink(url: trimmed)]
    }

    public func tgLoginQR() async throws -> TelegramLoginState {
        TelegramLoginState(stage: "qr")
    }

    public func tgLoginState() async throws -> TelegramLoginState {
        TelegramLoginState(stage: tgUserStatus.loginStage)
    }

    public func tgSendCode(phone: String) async throws -> TelegramLoginState {
        TelegramLoginState(stage: "code", phoneHint: phone)
    }

    public func tgResendCode() async throws -> TelegramLoginState {
        TelegramLoginState(stage: "code")
    }

    public func tgSignIn(code: String) async throws -> TelegramStatus {
        tgUserStatus = TelegramStatus(hasAPI: true, loggedIn: true, user: TelegramUser(firstName: "预览用户"))
        return tgUserStatus
    }

    public func tgPassword(_ password: String) async throws -> TelegramStatus {
        tgUserStatus = TelegramStatus(hasAPI: true, loggedIn: true, user: TelegramUser(firstName: "预览用户"))
        return tgUserStatus
    }

    public func tgCancelLogin() async {}

    public func tgLogout() async throws {
        tgUserStatus = TelegramStatus(hasAPI: tgUserStatus.hasAPI, customAPI: tgUserStatus.customAPI, apiID: tgUserStatus.apiID, loggedIn: false)
    }

    public func tgDialogs() async throws -> [TelegramDialog] {
        [
            TelegramDialog(id: "saved", url: "tg://saved", kind: "saved", title: "收藏夹")
        ]
    }

    public func tgOpen(url: String) async throws -> TelegramOpenResult {
        TelegramOpenResult(sessionID: "tg-sess-stub", url: url, title: "示例 Telegram 频道", counts: ["video": 1])
    }

    public func tgScan(sessionID: String, kind: TelegramMediaKind, limit: Int) async throws -> TelegramScanResult {
        let item = TelegramMediaItem(id: "tg-item-1", messageID: 1, kind: kind, name: "example.mp4", sizeBytes: 12_000_000)
        return TelegramScanResult(items: [item], loaded: 1, total: 1, done: true)
    }

    public func tgThumbs(sessionID: String, ids: [String]) async throws -> [String: String] { [:] }

    public func tgDownload(sessionID: String, ids: [String], saveDir: String) async throws -> PanAddTasksResult {
        let added = ids.map { id in
            PanTask(id: "tg-\(id)", provider: .telegram, name: "telegram_\(id).mp4", status: .queued, downloadedBytes: 0, totalBytes: -1, saveDirectory: saveDir)
        }
        tasks.insert(contentsOf: added, at: 0)
        broadcast(.tasksUpdated(updated: added, removedIDs: []))
        return PanAddTasksResult(added: added)
    }

    public func tgClose(sessionID: String) async {}

    // MARK: Helpers

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func broadcast(_ event: PanEngineEvent) {
        for cont in continuations.values {
            cont.yield(event)
        }
    }

    private func clone(_ task: PanTask, status: PanTaskStatus) -> PanTask {
        PanTask(
            id: task.id,
            provider: task.provider,
            name: task.name,
            status: status,
            downloadedBytes: task.downloadedBytes,
            totalBytes: task.totalBytes,
            saveDirectory: task.saveDirectory,
            filePath: task.filePath,
            phase: task.phase,
            errorMessage: task.errorMessage,
            speedBytesPerSecond: status == .running ? task.speedBytesPerSecond : 0,
            etaSeconds: task.etaSeconds,
            connections: task.connections,
            verified: task.verified,
            fileCount: task.fileCount,
            needsLogin: task.needsLogin,
            retryAtMillis: task.retryAtMillis,
            createdAtMillis: task.createdAtMillis,
            finishedAtMillis: task.finishedAtMillis
        )
    }
}
