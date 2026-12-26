import Foundation

// MARK: - Wire Envelopes & Dynamic JSON Helpers (pan/cmd/pan-engine/main.go)

/// Outgoing JSON-RPC request line (`{"id":1,"method":"...","params":{...}}`).
struct WireRPCRequest<Params: Encodable>: Encodable {
    let id: Int64
    let method: String
    let params: Params
}

struct WireEmptyParams: Encodable {}

/// Raw incoming JSON line pre-parsed on the dedicated serial background queue.
enum ParsedEngineLine: Sendable {
    case reply(id: Int64, resultData: Data?, errorMessage: String?)
    case event(ParsedEngineEvent)
}

enum ParsedEngineEvent: Sendable {
    case ready(version: String, settings: PanEngineSettings, maxAutoRetries: Int)
    case tasksUpdated(updated: [PanTask], removedIDs: [String])
    case progress(totalSpeedBytesPerSecond: Int64, items: [PanProgressUpdate])
    case addProgress(PanAddProgress)
    case listProgress(PanListProgress)
    case tgScanProgress(TelegramScanProgress)
    case captchaAsked
    case fatal(message: String)
    case exited(expected: Bool, reason: String)
}

// MARK: - Incoming Line Parser (Runs on Dedicated Serial Queue)

enum PanWireParser {
    private static let decoder = JSONDecoder()
    private static let encoder = JSONEncoder()

    static func encodeRequest<P: Encodable>(id: Int64, method: String, params: P) throws -> String {
        let data = try encoder.encode(WireRPCRequest(id: id, method: method, params: params))
        guard let line = String(data: data, encoding: .utf8) else {
            throw PanEngineError.transportError("无法将 JSON 请求编码为 UTF-8")
        }
        return line
    }

    static func decodeResult<T: Decodable>(_ type: T.Type, from data: Data?, method: String) throws -> T {
        guard let data else {
            throw PanEngineError.decodingFailed("\(method) 返回空结果")
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw PanEngineError.decodingFailed("\(method): \(error.localizedDescription)")
        }
    }

    /// Parses one JSON line emitted by Go `pan-engine` / `panmobile` off the main thread.
    static func parseLine(_ line: String) -> ParsedEngineLine? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return nil
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        // 1. Reply message (`{"id": 1, "result": ..., "error": "..."}`)
        if let idNum = obj["id"] as? NSNumber {
            let id = idNum.int64Value
            if id != 0 {
                let errString = obj["error"] as? String
                let errorMessage = (errString?.isEmpty == false) ? errString : nil
                var resultData: Data?
                if let resultObj = obj["result"], !(resultObj is NSNull) {
                    resultData = try? JSONSerialization.data(withJSONObject: resultObj, options: [.fragmentsAllowed])
                }
                return .reply(id: id, resultData: resultData, errorMessage: errorMessage)
            }
        }

        // 2. Push event (`{"event": "...", "data": ...}`)
        guard let eventName = obj["event"] as? String, !eventName.isEmpty else {
            return nil
        }

        let rawDataObj = obj["data"]
        let eventData: Data? = {
            guard let rawDataObj, !(rawDataObj is NSNull) else { return nil }
            return try? JSONSerialization.data(withJSONObject: rawDataObj, options: [.fragmentsAllowed])
        }()

        switch eventName {
        case "ready":
            if let eventData, let wire = try? decoder.decode(WireReadyEvent.self, from: eventData) {
                let settings = wire.settings?.toDomain() ?? PanEngineSettings()
                let retries = wire.settings?.maxAutoRetries ?? 3
                return .event(.ready(version: wire.version ?? "", settings: settings, maxAutoRetries: retries))
            }
            return .event(.ready(version: "", settings: PanEngineSettings(), maxAutoRetries: 3))

        case "tasks":
            guard let eventData, let wire = try? decoder.decode(WireTasksChangedEvent.self, from: eventData) else {
                return nil
            }
            return .event(.tasksUpdated(
                updated: (wire.updated ?? []).map { $0.toDomain() },
                removedIDs: wire.removed ?? []
            ))

        case "progress":
            guard let eventData, let wire = try? decoder.decode(WireProgressEvent.self, from: eventData) else {
                return nil
            }
            return .event(.progress(
                totalSpeedBytesPerSecond: wire.totalSpeed ?? 0,
                items: (wire.items ?? []).map { $0.toDomain() }
            ))

        case "addProgress":
            guard let eventData, let wire = try? decoder.decode(WireAddProgressEvent.self, from: eventData) else {
                return nil
            }
            return .event(.addProgress(wire.toDomain()))

        case "listProgress":
            guard let eventData, let wire = try? decoder.decode(WireListProgressEvent.self, from: eventData) else {
                return nil
            }
            return .event(.listProgress(wire.toDomain()))

        case "tgScanProgress":
            guard let eventData, let wire = try? decoder.decode(WireTgScanProgressEvent.self, from: eventData) else {
                return nil
            }
            return .event(.tgScanProgress(wire.toDomain()))

        case "captcha":
            return .event(.captchaAsked)

        case "fatal":
            let message: String
            if let s = rawDataObj as? String, !s.isEmpty {
                message = s
            } else if let dict = rawDataObj as? [String: Any], let m = dict["message"] as? String, !m.isEmpty {
                message = m
            } else {
                message = "网盘解析组件出错"
            }
            return .event(.fatal(message: message))

        case "exit":
            if let eventData, let wire = try? decoder.decode(WireExitEvent.self, from: eventData) {
                return .event(.exited(expected: wire.expected ?? false, reason: wire.reason ?? ""))
            }
            return .event(.exited(expected: false, reason: "网盘解析组件已退出"))

        default:
            return nil
        }
    }
}

// MARK: - Flexible Primitives

/// Decodes Go fields that may arrive as either a JSON integer (`int64`) or string.
struct FlexibleStringID: Decodable, Sendable {
    let value: String

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self.value = str
        } else if let intVal = try? container.decode(Int64.self) {
            self.value = String(intVal)
        } else if let dblVal = try? container.decode(Double.self) {
            self.value = String(Int64(dblVal))
        } else {
            self.value = ""
        }
    }
}

/// Drives the engine knows but this app has no screens for yet. Left in, they would show up as 直链.
func isProviderWithoutScreens(_ raw: String?) -> Bool {
    raw == "uc" || raw == "xunlei"
}

func decodeProvider(_ raw: String?) -> PanProvider {
    guard let raw else { return .direct }
    if let exact = PanProvider(rawValue: raw) {
        return exact
    }
    switch raw.lowercased() {
    case "123", "123pan", "cloud123":
        return .cloud123
    case "bt", "magnet":
        return .torrent
    case "tg":
        return .telegram
    default:
        return .direct
    }
}

// MARK: - Share Detection & Browsing Wire Types

struct WirePanLink: Codable, Sendable {
    let provider: String?
    let providerName: String?
    let url: String?
    let id: String?
    let pwd: String?
    let extra: [String: String]?

    init(from link: PanLink) {
        self.provider = link.provider.rawValue
        self.providerName = link.providerName
        self.url = link.url
        self.id = link.id
        self.pwd = link.pwd
        self.extra = link.extra
    }

    func toDomain() -> PanLink {
        let prov = decodeProvider(provider)
        return PanLink(
            provider: prov,
            providerName: (providerName?.isEmpty == false) ? providerName : prov.displayName,
            url: url ?? "",
            id: id ?? "",
            pwd: pwd ?? "",
            extra: extra
        )
    }
}

struct WireDetectResult: Decodable, Sendable {
    let shares: [WirePanLink]?
    let direct: [String]?
    let unknown: [String]?
}

struct WireShareEntry: Codable, Sendable {
    let id: String?
    let name: String?
    let isDir: Bool?
    let size: Int64?
    let path: String?
    let modTime: Int64?

    init(from entry: PanShareEntry) {
        self.id = entry.id
        self.name = entry.name
        self.isDir = entry.isDirectory
        self.size = entry.sizeBytes
        self.path = entry.relativePath
        self.modTime = entry.modifiedUnixSeconds
    }

    func toDomain() -> PanShareEntry {
        PanShareEntry(
            id: id ?? "",
            name: name ?? "",
            isDirectory: isDir ?? false,
            sizeBytes: size ?? ((isDir ?? false) ? -1 : 0),
            relativePath: path ?? "",
            modifiedUnixSeconds: modTime ?? 0
        )
    }
}

struct WireOpenShareResult: Decodable, Sendable {
    let sessionId: String?
    let provider: String?
    let providerName: String?
    let title: String?
    let entries: [WireShareEntry]?
    let needPassword: Bool?
    let passwordLabel: String?
    let wrongPassword: Bool?
    let downloadNote: String?

    func toDomain() -> PanOpenShareResult {
        let prov = decodeProvider(provider)
        return PanOpenShareResult(
            sessionID: sessionId ?? "",
            provider: prov,
            providerName: (providerName?.isEmpty == false) ? providerName : prov.displayName,
            title: title ?? "",
            entries: (entries ?? []).map { $0.toDomain() },
            needPassword: needPassword ?? false,
            passwordLabel: (passwordLabel?.isEmpty == false) ? passwordLabel! : "提取码",
            wrongPassword: wrongPassword ?? false,
            downloadNote: downloadNote ?? ""
        )
    }
}

struct WireTreeResult: Decodable, Sendable {
    let dirs: [String: [WireShareEntry]]?
    let failed: Int?
    let truncated: Bool?

    func flattenedEntries(preferredOrder ids: [String]) -> [PanShareEntry] {
        guard let dirs else { return [] }
        var seenKeys = Set<String>()
        var result: [PanShareEntry] = []

        for key in ids where dirs[key] != nil {
            seenKeys.insert(key)
            if let list = dirs[key] {
                result.append(contentsOf: list.map { $0.toDomain() })
            }
        }
        for key in dirs.keys.sorted() where !seenKeys.contains(key) {
            if let list = dirs[key] {
                result.append(contentsOf: list.map { $0.toDomain() })
            }
        }
        return result
    }
}

struct WireStageNote: Decodable, Sendable {
    let text: String?
    let warn: Bool?
    let warning: Bool?
    let login: Bool?
    let needsLogin: Bool?

    func toDomain() -> PanStageNote {
        PanStageNote(
            text: text ?? "",
            warning: warn ?? warning ?? false,
            needsLogin: login ?? needsLogin ?? false
        )
    }
}

struct WireAddTasksResult: Decodable, Sendable {
    let added: [WireTaskView]?
    let errors: [String]?

    func toDomain() -> PanAddTasksResult {
        PanAddTasksResult(
            added: (added ?? []).map { $0.toDomain() },
            errors: errors ?? []
        )
    }
}

// MARK: - Accounts & Captcha Wire Types

struct WireAccountView: Decodable, Sendable {
    let provider: String?
    let providerName: String?
    let loggedIn: Bool?
    let expired: Bool?
    let checked: Bool?
    let uid: String?
    let nickname: String?
    let vip: String?
    let vipLabel: String?
    let isVip: Bool?
    let isVIP: Bool?
    let expiresAt: Int64?
    let canLogin: Bool?
    let note: String?

    func toDomain() -> PanAccount {
        let prov = decodeProvider(provider)
        return PanAccount(
            provider: prov,
            providerName: (providerName?.isEmpty == false) ? providerName : prov.displayName,
            loggedIn: loggedIn ?? false,
            expired: expired ?? false,
            checked: checked ?? false,
            uid: uid ?? "",
            nickname: nickname ?? "",
            vipLabel: vip ?? vipLabel ?? "",
            isVIP: isVip ?? isVIP ?? false,
            expiresAt: expiresAt ?? 0,
            canLogin: canLogin ?? prov.supportsAccountLogin,
            note: note ?? ""
        )
    }
}

struct WireQRLogin: Decodable, Sendable {
    let id: String?
    let image: String?
    let imageDataURI: String?
    let hint: String?
    let link: String?
    let link2: String?

    func toDomain() -> PanQRLogin {
        PanQRLogin(
            id: id ?? "",
            imageDataURI: image ?? imageDataURI ?? "",
            hint: hint ?? "",
            browserLink: (link?.isEmpty == false) ? link : nil,
            fallbackLink: (link2?.isEmpty == false) ? link2 : nil
        )
    }
}

struct WireQRPollResult: Decodable, Sendable {
    let state: String?
    let status: String?
    let message: String?
    let account: WireAccountView?

    func toDomain() -> PanQRPollResult {
        let rawState = (state ?? status ?? "waiting").lowercased()
        let mapped: PanQRPollStatus
        switch rawState {
        case "waiting": mapped = .waiting
        case "scanned": mapped = .scanned
        case "confirmed": mapped = .confirmed
        case "expired": mapped = .expired
        default: mapped = .error
        }
        return PanQRPollResult(
            status: mapped,
            message: message ?? "",
            account: account?.toDomain()
        )
    }
}

struct WireCaptchaView: Decodable, Sendable {
    let id: String?
    let provider: String?
    let image: String?
    let prompt: String?
    let expiresAt: Int64?

    func toDomain() -> PanCaptchaChallenge {
        PanCaptchaChallenge(
            id: id ?? "",
            provider: decodeProvider(provider),
            imageDataURI: image ?? "",
            prompt: prompt ?? "",
            expiresAtMillis: expiresAt ?? 0
        )
    }
}

// MARK: - Queue & Settings Wire Types

struct WireTaskView: Decodable, Sendable {
    let id: String?
    let provider: String?
    let name: String?
    let saveDir: String?
    let filePath: String?
    let size: Int64?
    let downloaded: Int64?
    let status: String?
    let phase: String?
    let error: String?
    let needLogin: Bool?
    let speed: Int64?
    let eta: Int64?
    let conns: Int?
    let createdAt: Int64?
    let finishedAt: Int64?
    let retryAt: Int64?
    let verified: String?
    let files: Int?

    func toDomain() -> PanTask {
        let mappedStatus = PanTaskStatus(rawValue: (status ?? "queued").lowercased()) ?? .queued
        return PanTask(
            id: id ?? "",
            provider: decodeProvider(provider),
            name: name ?? "",
            status: mappedStatus,
            downloadedBytes: downloaded ?? 0,
            totalBytes: size ?? -1,
            saveDirectory: saveDir ?? "",
            filePath: filePath ?? "",
            phase: phase ?? "",
            errorMessage: error ?? "",
            speedBytesPerSecond: speed ?? 0,
            etaSeconds: eta ?? -1,
            connections: conns ?? 0,
            verified: verified ?? "",
            fileCount: files ?? 0,
            needsLogin: needLogin ?? false,
            retryAtMillis: retryAt ?? 0,
            createdAtMillis: createdAt ?? 0,
            finishedAtMillis: finishedAt ?? 0
        )
    }
}

struct WireEngineSettings: Codable, Sendable {
    let downloadDir: String?
    let maxConcurrent: Int?
    let connsPerTask: Int?
    let speedLimitKB: Int64?
    let maxAutoRetries: Int?
    let proxy: String?
    let clipboardWatch: Bool?
    let closeAction: String?
    let theme: String?

    init(from domain: PanEngineSettings, maxAutoRetries: Int = 3) {
        self.downloadDir = domain.downloadDirectory
        self.maxConcurrent = domain.maxConcurrentTasks
        self.connsPerTask = domain.connectionsPerFile
        if domain.speedLimitBytesPerSecond <= 0 {
            self.speedLimitKB = 0
        } else {
            self.speedLimitKB = max(1, domain.speedLimitBytesPerSecond / 1024)
        }
        self.maxAutoRetries = maxAutoRetries
        self.proxy = domain.proxyURL
        self.clipboardWatch = false
        self.closeAction = ""
        self.theme = ""
    }

    func toDomain() -> PanEngineSettings {
        PanEngineSettings(
            downloadDirectory: downloadDir ?? "",
            maxConcurrentTasks: maxConcurrent ?? 2,
            connectionsPerFile: connsPerTask ?? 8,
            speedLimitBytesPerSecond: max(0, (speedLimitKB ?? 0)) * 1024,
            proxyURL: proxy ?? ""
        )
    }
}

// MARK: - Telegram Wire Types

struct WireTelegramUser: Decodable, Sendable {
    let id: Int64?
    let name: String?
    let firstName: String?
    let lastName: String?
    let username: String?
    let phone: String?

    func toDomain() -> TelegramUser {
        let resolvedFirst: String
        let resolvedLast: String
        if let first = firstName, !first.isEmpty {
            resolvedFirst = first
            resolvedLast = lastName ?? ""
        } else if let fullName = name?.trimmingCharacters(in: .whitespacesAndNewlines), !fullName.isEmpty {
            let parts = fullName.split(separator: " ", maxSplits: 1).map(String.init)
            resolvedFirst = parts.first ?? fullName
            resolvedLast = parts.count > 1 ? parts[1] : ""
        } else {
            resolvedFirst = ""
            resolvedLast = ""
        }
        return TelegramUser(
            id: id ?? 0,
            firstName: resolvedFirst,
            lastName: resolvedLast,
            username: username ?? "",
            phone: phone ?? ""
        )
    }
}

struct WireTelegramStatus: Decodable, Sendable {
    let hasApi: Bool?
    let builtinApi: Bool?
    let customApi: Bool?
    let apiId: Int?
    let loggedIn: Bool?
    let user: WireTelegramUser?
    let login: String?

    func toDomain() -> TelegramStatus {
        TelegramStatus(
            hasAPI: hasApi ?? false,
            builtinAPI: builtinApi ?? false,
            customAPI: customApi ?? false,
            apiID: apiId ?? 0,
            loggedIn: loggedIn ?? false,
            user: user?.toDomain(),
            loginStage: login ?? ""
        )
    }
}

struct WireTelegramLoginState: Decodable, Sendable {
    let stage: String?
    let qr: String?
    let qrImage: String?
    let codeVia: String?
    let hint: String?
    let error: String?
    let user: WireTelegramUser?

    func toDomain() -> TelegramLoginState {
        TelegramLoginState(
            stage: stage ?? "",
            qrImageDataURI: qrImage ?? qr ?? "",
            phoneHint: codeVia ?? "",
            passwordHint: hint ?? "",
            errorMessage: error ?? ""
        )
    }

    func toTelegramStatus() -> TelegramStatus {
        let st = (stage ?? "").lowercased()
        let isDone = (st == "done")
        return TelegramStatus(
            hasAPI: true,
            builtinAPI: false,
            customAPI: false,
            apiID: 0,
            loggedIn: isDone,
            user: user?.toDomain(),
            loginStage: isDone ? "" : (stage ?? "")
        )
    }
}

struct WireTelegramLink: Decodable, Sendable {
    let url: String?
    let username: String?
    let channel: Int64?
    let peerId: Int64?
    let post: Int?
    let postId: Int?

    func toDomain() -> TelegramLink {
        TelegramLink(
            url: url ?? "",
            username: username ?? "",
            peerID: channel ?? peerId ?? 0,
            postID: post ?? postId ?? 0
        )
    }
}

struct WireTelegramDialog: Decodable, Sendable {
    let id: FlexibleStringID?
    let url: String?
    let kind: String?
    let title: String?
    let username: String?
    let avatar: String?

    func toDomain() -> TelegramDialog {
        TelegramDialog(
            id: id?.value ?? "",
            url: url ?? "",
            kind: kind ?? "",
            title: title ?? "",
            username: username ?? "",
            avatarDataURI: avatar ?? ""
        )
    }
}

struct WireTelegramMediaItem: Decodable, Sendable {
    let id: String?
    let msgId: Int?
    let kind: String?
    let name: String?
    let title: String?
    let caption: String?
    let size: Int64?
    let duration: Int?
    let width: Int?
    let height: Int?
    let mime: String?
    let date: Int64?
    let thumb: String?

    func toDomain() -> TelegramMediaItem {
        let mappedKind = TelegramMediaKind(rawValue: (kind ?? "file").lowercased()) ?? .file
        return TelegramMediaItem(
            id: id ?? String(msgId ?? 0),
            messageID: msgId ?? 0,
            kind: mappedKind,
            name: name ?? "",
            title: title,
            caption: caption ?? "",
            sizeBytes: size ?? -1,
            durationSeconds: duration ?? 0,
            width: width ?? 0,
            height: height ?? 0,
            mimeType: mime ?? "",
            dateUnixSeconds: date ?? 0,
            thumbnailDataURI: thumb ?? ""
        )
    }
}

struct WireTelegramOpenResult: Decodable, Sendable {
    let sessionId: String?
    let url: String?
    let peerId: Int64?
    let kind: String?
    let title: String?
    let username: String?
    let about: String?
    let members: Int?
    let avatar: String?
    let noforwards: Bool?
    let counts: [String: Int]?
    let post: Int?
    let postItems: [WireTelegramMediaItem]?
    let postError: String?
    let note: String?

    func toDomain() -> TelegramOpenResult {
        TelegramOpenResult(
            sessionID: sessionId ?? "",
            url: url ?? "",
            peerID: peerId ?? 0,
            kind: kind ?? "channel",
            title: title ?? "",
            username: username ?? "",
            about: about ?? "",
            members: members ?? 0,
            avatarDataURI: avatar ?? "",
            noForwards: noforwards ?? false,
            counts: counts ?? [:],
            postID: post ?? 0,
            postItems: (postItems ?? []).map { $0.toDomain() },
            postError: postError ?? "",
            note: note ?? ""
        )
    }
}

struct WireTelegramScanResult: Decodable, Sendable {
    let items: [WireTelegramMediaItem]?
    let loaded: Int?
    let total: Int?
    let done: Bool?

    func toDomain() -> TelegramScanResult {
        TelegramScanResult(
            items: (items ?? []).map { $0.toDomain() },
            loaded: loaded ?? 0,
            total: total ?? 0,
            done: done ?? true
        )
    }
}

// MARK: - Event Wire Payloads

struct WireReadyEvent: Decodable, Sendable {
    let version: String?
    let settings: WireEngineSettings?
}

struct WireTasksChangedEvent: Decodable, Sendable {
    let updated: [WireTaskView]?
    let removed: [String]?
}

struct WireProgressItem: Decodable, Sendable {
    let id: String?
    let downloaded: Int64?
    let size: Int64?
    let speed: Int64?
    let eta: Int64?
    let phase: String?

    func toDomain() -> PanProgressUpdate {
        PanProgressUpdate(
            taskID: id ?? "",
            downloadedBytes: downloaded ?? 0,
            totalBytes: size ?? -1,
            speedBytesPerSecond: speed ?? 0,
            etaSeconds: eta ?? -1,
            phase: phase ?? ""
        )
    }
}

struct WireProgressEvent: Decodable, Sendable {
    let totalSpeed: Int64?
    let items: [WireProgressItem]?
}

struct WireAddProgressEvent: Decodable, Sendable {
    let sessionId: String?
    let folders: Int?
    let files: Int?

    func toDomain() -> PanAddProgress {
        PanAddProgress(
            sessionID: sessionId ?? "",
            folders: folders ?? 0,
            files: files ?? 0
        )
    }
}

struct WireListProgressEvent: Decodable, Sendable {
    let sessionId: String?
    let dirId: String?
    let loaded: Int?
    let total: Int?
    let entries: [WireShareEntry]?

    func toDomain() -> PanListProgress {
        PanListProgress(
            sessionID: sessionId ?? "",
            dirID: dirId ?? "",
            loaded: loaded ?? 0,
            total: total ?? 0,
            firstPageEntries: (entries ?? []).map { $0.toDomain() }
        )
    }
}

struct WireTgScanProgressEvent: Decodable, Sendable {
    let sessionId: String?
    let kind: String?
    let loaded: Int?
    let total: Int?

    func toDomain() -> TelegramScanProgress {
        TelegramScanProgress(
            sessionID: sessionId ?? "",
            kind: kind ?? "",
            loaded: loaded ?? 0,
            total: total ?? 0
        )
    }
}

struct WireExitEvent: Decodable, Sendable {
    let expected: Bool?
    let reason: String?
}
