import Foundation

// MARK: - Providers & Errors (PLAN.md §5.2 / §15.5)

public enum PanProvider: String, Sendable, Equatable, CaseIterable, Codable {
    case baidu
    case quark
    case cloud123 = "pan123"
    case mega
    case pikpak
    case direct
    case torrent
    case telegram

    public var displayName: String {
        switch self {
        case .baidu: return "百度网盘"
        case .quark: return "夸克网盘"
        case .cloud123: return "123云盘"
        case .mega: return "Mega"
        case .pikpak: return "PikPak"
        case .direct: return "直链"
        case .torrent: return "BT 种子"
        case .telegram: return "Telegram"
        }
    }

    public var supportsAccountLogin: Bool {
        switch self {
        case .baidu, .quark, .cloud123, .pikpak:
            return true
        case .mega, .direct, .torrent, .telegram:
            return false
        }
    }
}

public enum PanEngineError: Error, Sendable, Equatable, LocalizedError {
    case notRunning
    case startupFailed(String)
    case transportError(String)
    case rpcError(method: String, message: String)
    case decodingFailed(String)
    case cancelled
    case timeout

    public var errorDescription: String? {
        switch self {
        case .notRunning: return "网盘解析组件没有运行"
        case .startupFailed(let msg): return "网盘引擎启动失败：\(msg)"
        case .transportError(let msg): return "网盘引擎通信失败：\(msg)"
        case .rpcError(_, let message): return message
        case .decodingFailed(let msg): return "网盘响应解码失败：\(msg)"
        case .cancelled: return "已取消"
        case .timeout: return "网盘解析组件响应超时"
        }
    }
}

// MARK: - Share Detection & Browsing (pan/internal/share + pan/internal/core)

public struct PanLink: Sendable, Equatable, Codable {
    public let provider: PanProvider
    public let providerName: String
    public let url: String
    public let id: String
    public let pwd: String
    public let extra: [String: String]?

    public init(
        provider: PanProvider,
        providerName: String? = nil,
        url: String,
        id: String = "",
        pwd: String = "",
        extra: [String: String]? = nil
    ) {
        self.provider = provider
        self.providerName = providerName ?? provider.displayName
        self.url = url
        self.id = id
        self.pwd = pwd
        self.extra = extra
    }
}

public struct PanDetectResult: Sendable, Equatable, Codable {
    public let provider: PanProvider
    public let normalizedURL: String
    public let extractionCode: String?
    public let link: PanLink

    public init(provider: PanProvider, normalizedURL: String, extractionCode: String? = nil, link: PanLink? = nil) {
        self.provider = provider
        self.normalizedURL = normalizedURL
        self.extractionCode = extractionCode
        self.link = link ?? PanLink(provider: provider, url: normalizedURL, pwd: extractionCode ?? "")
    }
}

/// What `listTree` has read, by folder id. A folder missing from `folders` could not be read.
public struct PanShareTree: Sendable, Equatable {
    public let folders: [String: [PanShareEntry]]
    public let hasFailures: Bool
    /// Too many entries: the engine stopped before the end.
    public let isTruncated: Bool

    public init(folders: [String: [PanShareEntry]] = [:], hasFailures: Bool = false, isTruncated: Bool = false) {
        self.folders = folders
        self.hasFailures = hasFailures
        self.isTruncated = isTruncated
    }
}

public struct PanShareEntry: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let name: String
    public let isDirectory: Bool
    public let sizeBytes: Int64
    public let relativePath: String
    public let modifiedUnixSeconds: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case isDirectory = "isDir"
        case sizeBytes = "size"
        case relativePath = "path"
        case modifiedUnixSeconds = "modTime"
    }

    public init(
        id: String,
        name: String,
        isDirectory: Bool,
        sizeBytes: Int64,
        relativePath: String = "",
        modifiedUnixSeconds: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.isDirectory = isDirectory
        self.sizeBytes = sizeBytes
        self.relativePath = relativePath.isEmpty ? name : relativePath
        self.modifiedUnixSeconds = modifiedUnixSeconds
    }
}

public struct PanOpenShareResult: Sendable, Equatable, Codable {
    public let sessionID: String
    public let provider: PanProvider
    public let providerName: String
    public let title: String
    public let entries: [PanShareEntry]
    public let needPassword: Bool
    public let passwordLabel: String
    public let wrongPassword: Bool
    public let downloadNote: String

    public init(
        sessionID: String,
        provider: PanProvider,
        providerName: String? = nil,
        title: String,
        entries: [PanShareEntry] = [],
        needPassword: Bool = false,
        passwordLabel: String = "提取码",
        wrongPassword: Bool = false,
        downloadNote: String = ""
    ) {
        self.sessionID = sessionID
        self.provider = provider
        self.providerName = providerName ?? provider.displayName
        self.title = title
        self.entries = entries
        self.needPassword = needPassword
        self.passwordLabel = passwordLabel
        self.wrongPassword = wrongPassword
        self.downloadNote = downloadNote
    }
}

public struct PanStageNote: Sendable, Equatable, Codable {
    public let text: String
    public let warning: Bool
    public let needsLogin: Bool

    public init(text: String = "", warning: Bool = false, needsLogin: Bool = false) {
        self.text = text
        self.warning = warning
        self.needsLogin = needsLogin
    }
}

public struct PanAddTasksResult: Sendable, Equatable, Codable {
    public let added: [PanTask]
    public let errors: [String]

    public init(added: [PanTask] = [], errors: [String] = []) {
        self.added = added
        self.errors = errors
    }
}

// MARK: - Accounts & Captcha (pan/internal/core/accounts.go & captcha.go)

public struct PanAccount: Identifiable, Sendable, Equatable, Codable {
    public let provider: PanProvider
    public let providerName: String
    public let loggedIn: Bool
    public let expired: Bool
    public let checked: Bool
    public let uid: String
    public let nickname: String
    public let vipLabel: String
    public let isVIP: Bool
    public let expiresAt: Int64
    public let canLogin: Bool
    public let note: String

    public var id: String { provider.rawValue }

    public init(
        provider: PanProvider,
        providerName: String? = nil,
        loggedIn: Bool = false,
        expired: Bool = false,
        checked: Bool = false,
        uid: String = "",
        nickname: String = "",
        vipLabel: String = "",
        isVIP: Bool = false,
        expiresAt: Int64 = 0,
        canLogin: Bool = true,
        note: String = ""
    ) {
        self.provider = provider
        self.providerName = providerName ?? provider.displayName
        self.loggedIn = loggedIn
        self.expired = expired
        self.checked = checked
        self.uid = uid
        self.nickname = nickname
        self.vipLabel = vipLabel
        self.isVIP = isVIP
        self.expiresAt = expiresAt
        self.canLogin = canLogin
        self.note = note
    }
}

public struct PanQRLogin: Sendable, Equatable, Codable {
    public let id: String
    public let imageDataURI: String
    public let hint: String
    public let browserLink: String?
    public let fallbackLink: String?

    public init(id: String, imageDataURI: String, hint: String, browserLink: String? = nil, fallbackLink: String? = nil) {
        self.id = id
        self.imageDataURI = imageDataURI
        self.hint = hint
        self.browserLink = browserLink
        self.fallbackLink = fallbackLink
    }
}

public enum PanQRPollStatus: String, Sendable, Equatable, Codable {
    case waiting
    case scanned
    case expired
    case confirmed
    case error
}

public struct PanQRPollResult: Sendable, Equatable, Codable {
    public let status: PanQRPollStatus
    public let message: String
    public let account: PanAccount?

    public init(status: PanQRPollStatus, message: String = "", account: PanAccount? = nil) {
        self.status = status
        self.message = message
        self.account = account
    }
}

public struct PanCaptchaChallenge: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let provider: PanProvider
    public let imageDataURI: String
    public let prompt: String
    public let expiresAtMillis: Int64

    public init(id: String, provider: PanProvider, imageDataURI: String, prompt: String = "", expiresAtMillis: Int64 = 0) {
        self.id = id
        self.provider = provider
        self.imageDataURI = imageDataURI
        self.prompt = prompt
        self.expiresAtMillis = expiresAtMillis
    }
}

// MARK: - Queue Tasks & Settings (pan/internal/queue/types.go)

/// Mirrors Go `queue.Status` (`queued` / `running` / `paused` / `completed` / `failed`).
public enum PanTaskStatus: String, Sendable, Equatable, CaseIterable, Codable {
    case queued
    case running
    case paused
    case completed
    case failed

    /// Convenience alias preserved from M0 naming.
    public static let done: PanTaskStatus = .completed
}

public struct PanTask: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let provider: PanProvider
    public let name: String
    public let saveDirectory: String
    public let filePath: String
    public let status: PanTaskStatus
    public let phase: String
    public let errorMessage: String
    public let downloadedBytes: Int64
    public let totalBytes: Int64
    public let speedBytesPerSecond: Int64
    public let etaSeconds: Int64
    public let connections: Int
    public let verified: String
    public let fileCount: Int
    public let needsLogin: Bool
    public let retryAtMillis: Int64
    public let createdAtMillis: Int64
    public let finishedAtMillis: Int64

    public init(
        id: String,
        provider: PanProvider,
        name: String,
        status: PanTaskStatus,
        downloadedBytes: Int64,
        totalBytes: Int64,
        saveDirectory: String = "",
        filePath: String = "",
        phase: String = "",
        errorMessage: String = "",
        speedBytesPerSecond: Int64 = 0,
        etaSeconds: Int64 = -1,
        connections: Int = 0,
        verified: String = "",
        fileCount: Int = 0,
        needsLogin: Bool = false,
        retryAtMillis: Int64 = 0,
        createdAtMillis: Int64 = 0,
        finishedAtMillis: Int64 = 0
    ) {
        self.id = id
        self.provider = provider
        self.name = name
        self.saveDirectory = saveDirectory
        self.filePath = filePath
        self.status = status
        self.phase = phase
        self.errorMessage = errorMessage
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.speedBytesPerSecond = speedBytesPerSecond
        self.etaSeconds = etaSeconds
        self.connections = connections
        self.verified = verified
        self.fileCount = fileCount
        self.needsLogin = needsLogin
        self.retryAtMillis = retryAtMillis
        self.createdAtMillis = createdAtMillis
        self.finishedAtMillis = finishedAtMillis
    }

    public var isActive: Bool {
        status == .queued || status == .running
    }

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(max(Double(downloadedBytes) / Double(totalBytes), 0), 1)
    }
}

public struct PanEngineSettings: Sendable, Equatable, Codable {
    public var downloadDirectory: String
    public var maxConcurrentTasks: Int
    public var connectionsPerFile: Int
    public var speedLimitBytesPerSecond: Int64
    public var proxyURL: String

    public init(
        downloadDirectory: String = "",
        maxConcurrentTasks: Int = 2,
        connectionsPerFile: Int = 8,
        speedLimitBytesPerSecond: Int64 = 0,
        proxyURL: String = ""
    ) {
        self.downloadDirectory = downloadDirectory
        self.maxConcurrentTasks = maxConcurrentTasks
        self.connectionsPerFile = connectionsPerFile
        self.speedLimitBytesPerSecond = speedLimitBytesPerSecond
        self.proxyURL = proxyURL
    }
}

// MARK: - Telegram Models (pan/internal/provider/telegram)

public struct TelegramUser: Sendable, Equatable, Codable {
    public let id: Int64
    public let firstName: String
    public let lastName: String
    public let username: String
    public let phone: String

    public init(id: Int64 = 0, firstName: String = "", lastName: String = "", username: String = "", phone: String = "") {
        self.id = id
        self.firstName = firstName
        self.lastName = lastName
        self.username = username
        self.phone = phone
    }

    public var displayName: String {
        let joined = [firstName, lastName].filter { !$0.isEmpty }.joined(separator: " ")
        return joined.isEmpty ? (username.isEmpty ? phone : "@\(username)") : joined
    }
}

public struct TelegramStatus: Sendable, Equatable, Codable {
    public let hasAPI: Bool
    public let builtinAPI: Bool
    public let customAPI: Bool
    public let apiID: Int
    public let loggedIn: Bool
    public let user: TelegramUser?
    public let loginStage: String

    public init(
        hasAPI: Bool = false,
        builtinAPI: Bool = false,
        customAPI: Bool = false,
        apiID: Int = 0,
        loggedIn: Bool = false,
        user: TelegramUser? = nil,
        loginStage: String = ""
    ) {
        self.hasAPI = hasAPI
        self.builtinAPI = builtinAPI
        self.customAPI = customAPI
        self.apiID = apiID
        self.loggedIn = loggedIn
        self.user = user
        self.loginStage = loginStage
    }
}

public struct TelegramLoginState: Sendable, Equatable, Codable {
    public let stage: String
    public let qrImageDataURI: String
    public let phoneHint: String
    public let passwordHint: String
    public let errorMessage: String

    public init(
        stage: String = "",
        qrImageDataURI: String = "",
        phoneHint: String = "",
        passwordHint: String = "",
        errorMessage: String = ""
    ) {
        self.stage = stage
        self.qrImageDataURI = qrImageDataURI
        self.phoneHint = phoneHint
        self.passwordHint = passwordHint
        self.errorMessage = errorMessage
    }
}

public struct TelegramLink: Sendable, Equatable, Codable {
    public let url: String
    public let username: String
    public let peerID: Int64
    public let postID: Int

    public init(url: String, username: String = "", peerID: Int64 = 0, postID: Int = 0) {
        self.url = url
        self.username = username
        self.peerID = peerID
        self.postID = postID
    }
}

public enum TelegramMediaKind: String, Sendable, Equatable, CaseIterable, Codable {
    case post
    case video
    case audio
    case voice
    case round
    case file

    public var displayName: String {
        switch self {
        case .post: return "这条消息"
        case .video: return "视频"
        case .audio: return "音频"
        case .voice: return "语音"
        case .round: return "视频消息"
        case .file: return "文件"
        }
    }

    public static let scanKinds: [TelegramMediaKind] = [.video, .audio, .voice, .round, .file]
}

public struct TelegramDialog: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let url: String
    public let kind: String
    public let title: String
    public let username: String
    public let avatarDataURI: String

    public init(id: String, url: String, kind: String, title: String, username: String = "", avatarDataURI: String = "") {
        self.id = id
        self.url = url
        self.kind = kind
        self.title = title
        self.username = username
        self.avatarDataURI = avatarDataURI
    }
}

public struct TelegramMediaItem: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let messageID: Int
    public let kind: TelegramMediaKind
    public let name: String
    public let title: String
    public let caption: String
    public let sizeBytes: Int64
    public let durationSeconds: Int
    public let width: Int
    public let height: Int
    public let mimeType: String
    public let dateUnixSeconds: Int64
    public let thumbnailDataURI: String

    public init(
        id: String,
        messageID: Int,
        kind: TelegramMediaKind,
        name: String,
        title: String? = nil,
        caption: String = "",
        sizeBytes: Int64 = -1,
        durationSeconds: Int = 0,
        width: Int = 0,
        height: Int = 0,
        mimeType: String = "",
        dateUnixSeconds: Int64 = 0,
        thumbnailDataURI: String = ""
    ) {
        self.id = id
        self.messageID = messageID
        self.kind = kind
        self.name = name
        self.title = (title?.isEmpty == false) ? title! : name
        self.caption = caption
        self.sizeBytes = sizeBytes
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.mimeType = mimeType
        self.dateUnixSeconds = dateUnixSeconds
        self.thumbnailDataURI = thumbnailDataURI
    }
}

public struct TelegramOpenResult: Sendable, Equatable, Codable {
    public let sessionID: String
    public let url: String
    public let peerID: Int64
    public let kind: String
    public let title: String
    public let username: String
    public let about: String
    public let members: Int
    public let avatarDataURI: String
    public let noForwards: Bool
    public let counts: [String: Int]
    public let postID: Int
    public let postItems: [TelegramMediaItem]
    public let postError: String
    public let note: String

    public init(
        sessionID: String,
        url: String,
        peerID: Int64 = 0,
        kind: String = "channel",
        title: String,
        username: String = "",
        about: String = "",
        members: Int = 0,
        avatarDataURI: String = "",
        noForwards: Bool = false,
        counts: [String: Int] = [:],
        postID: Int = 0,
        postItems: [TelegramMediaItem] = [],
        postError: String = "",
        note: String = ""
    ) {
        self.sessionID = sessionID
        self.url = url
        self.peerID = peerID
        self.kind = kind
        self.title = title
        self.username = username
        self.about = about
        self.members = members
        self.avatarDataURI = avatarDataURI
        self.noForwards = noForwards
        self.counts = counts
        self.postID = postID
        self.postItems = postItems
        self.postError = postError
        self.note = note
    }
}

public struct TelegramScanResult: Sendable, Equatable, Codable {
    public let items: [TelegramMediaItem]
    public let loaded: Int
    public let total: Int
    public let done: Bool

    public init(items: [TelegramMediaItem] = [], loaded: Int = 0, total: Int = 0, done: Bool = true) {
        self.items = items
        self.loaded = loaded
        self.total = total
        self.done = done
    }
}

// MARK: - Streaming Engine Events (pan/cmd/pan-engine/main.go)

public struct PanProgressUpdate: Sendable, Equatable, Codable {
    public let taskID: String
    public let downloadedBytes: Int64
    public let totalBytes: Int64
    public let speedBytesPerSecond: Int64
    public let etaSeconds: Int64
    public let phase: String

    public init(
        taskID: String,
        downloadedBytes: Int64,
        totalBytes: Int64,
        speedBytesPerSecond: Int64,
        etaSeconds: Int64 = -1,
        phase: String = ""
    ) {
        self.taskID = taskID
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.speedBytesPerSecond = speedBytesPerSecond
        self.etaSeconds = etaSeconds
        self.phase = phase
    }
}

public struct PanAddProgress: Sendable, Equatable, Codable {
    public let sessionID: String
    public let folders: Int
    public let files: Int

    public init(sessionID: String, folders: Int, files: Int) {
        self.sessionID = sessionID
        self.folders = folders
        self.files = files
    }
}

public struct PanListProgress: Sendable, Equatable, Codable {
    public let sessionID: String
    public let dirID: String
    public let loaded: Int
    public let total: Int
    public let firstPageEntries: [PanShareEntry]

    public init(sessionID: String, dirID: String, loaded: Int, total: Int, firstPageEntries: [PanShareEntry] = []) {
        self.sessionID = sessionID
        self.dirID = dirID
        self.loaded = loaded
        self.total = total
        self.firstPageEntries = firstPageEntries
    }
}

public struct TelegramScanProgress: Sendable, Equatable, Codable {
    public let sessionID: String
    public let kind: String
    public let loaded: Int
    public let total: Int

    public init(sessionID: String, kind: String, loaded: Int, total: Int) {
        self.sessionID = sessionID
        self.kind = kind
        self.loaded = loaded
        self.total = total
    }
}

public enum PanEngineEvent: Sendable, Equatable {
    case ready(version: String, settings: PanEngineSettings)
    case tasksUpdated(updated: [PanTask], removedIDs: [String])
    case progress(totalSpeedBytesPerSecond: Int64, items: [PanProgressUpdate])
    case addProgress(PanAddProgress)
    case listProgress(PanListProgress)
    case tgScanProgress(TelegramScanProgress)
    case captchaAsked
    case fatal(message: String)
}
