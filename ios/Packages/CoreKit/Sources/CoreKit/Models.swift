import Foundation

// MARK: - Python Bridge & Diagnostics (PLAN.md §5.1 / §15.1)

/// Result of `pythonRuntime.diagnostics()` and `preload()` self-check.
public struct RuntimeDiagnostics: Sendable, Equatable, Codable {
    public let pythonVersion: String
    public let ytdlpVersion: String
    public let extractorCount: Int
    public let preloadDurationMs: Int
    public let isReady: Bool
    public let coreOverrideActive: Bool
    public let coreOverrideError: String?

    public init(
        pythonVersion: String,
        ytdlpVersion: String,
        extractorCount: Int,
        preloadDurationMs: Int,
        isReady: Bool,
        coreOverrideActive: Bool = false,
        coreOverrideError: String? = nil
    ) {
        self.pythonVersion = pythonVersion
        self.ytdlpVersion = ytdlpVersion
        self.extractorCount = extractorCount
        self.preloadDurationMs = preloadDurationMs
        self.isReady = isReady
        self.coreOverrideActive = coreOverrideActive
        self.coreOverrideError = coreOverrideError
    }
}

/// Errors thrown at the C/Python bridge boundary (`PyHost.c` / `ios_bridge.py`).
public enum PythonBridgeError: Error, Sendable, Equatable, LocalizedError {
    case notStarted
    case startupFailed(String)
    case encodingFailed(String)
    case decodingFailed(String)
    case unknownFunction(String)
    case remoteError(code: String, message: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notStarted:
            return "Python 解析内核尚未初始化"
        case .startupFailed(let msg):
            return "Python 内核启动失败：\(msg)"
        case .encodingFailed(let msg):
            return "请求参数编码失败：\(msg)"
        case .decodingFailed(let msg):
            return "内核返回数据解析失败：\(msg)"
        case .unknownFunction(let fn):
            return "内核未注册方法：\(fn)"
        case .remoteError(_, let message):
            return message
        case .cancelled:
            return "已取消"
        }
    }
}

/// Standard JSON envelope returned by `ios_bridge.dispatch(fn, args_json)`.
public struct PythonBridgeEnvelope<Payload: Decodable & Sendable>: Decodable, Sendable {
    public let ok: Bool
    public let data: Payload?
    public let error: String?
    public let code: String?
}

/// Whitelisted function names exposed by `ios_bridge.dispatch(fn, args_json)`.
public enum PythonBridgeFunction {
    // Lifecycle & runtime settings
    public static let initialize = "init"
    public static let preload = "preload"
    public static let diagnostics = "diagnostics"
    public static let setCodecPref = "set_codec_pref"
    public static let setShowHDR = "set_show_hdr"
    public static let setConnections = "set_connections"
    public static let setProxy = "set_proxy"

    // Link intake & parse
    public static let unwrapLinks = "unwrap_links"
    public static let extractURLs = "extract_urls"
    public static let noLinkReason = "no_link_reason"
    public static let needsQueue = "needs_queue"
    public static let parse = "parse"
    public static let disposeTask = "dispose_task"
    public static let releaseResult = "release_result"
    public static let cancelParse = "cancel_parse"
    public static let collectionEntries = "collection_entries"
    public static let collectionSwitch = "collection_switch"
    public static let biliFavorites = "bili_favorites"
    public static let collectionMore = "collection_more"
    public static let acceptSources = "accept_sources"
    public static let acceptSeriesPage = "accept_series_page"
    public static let douyinFavorites = "douyin_favorites"
    public static let verifyDouyinFavorites = "verify_douyin_favorites"
    public static let humanCheckDone = "human_check_done"
    public static let importKuaishouCatalog = "import_ks_catalog"

    // Download, cancellation & background handoff
    public static let download = "download"
    public static let cancelTask = "cancel_task"
    public static let handoffExport = "handoff_export"
    public static let handoffImport = "handoff_import"

    // Clip, cover, comments & danmaku
    public static let clipPrepare = "clip_prepare"
    public static let clipRead = "clip_read"
    public static let clipError = "clip_error"
    public static let clipClose = "clip_close"
    public static let cover = "cover"
    public static let description = "description"
    public static let commentsFetch = "comments_fetch"
    public static let cancelComments = "cancel_comments"
    public static let danmakuPrepare = "danmaku_prepare"

    // History, parse records & sections
    public static let historyAdd = "history_add"
    public static let historyList = "history_list"
    public static let historyDetails = "history_details"
    public static let historyOutputs = "history_outputs"
    public static let historyRename = "history_rename"
    public static let historyMove = "history_move"
    public static let historyDelete = "history_delete"
    public static let historyClear = "history_clear"
    public static let historySections = "history_sections"
    public static let sectionCreate = "section_create"
    public static let sectionUpdate = "section_update"
    public static let sectionHidden = "section_hidden"
    public static let sectionDelete = "section_delete"
    public static let parseAdd = "parse_add"
    public static let parseList = "parse_list"
    public static let parseCounts = "parse_counts"
    public static let parseRename = "parse_rename"
    public static let parseMove = "parse_move"
    public static let parseDelete = "parse_delete"
    public static let parseClear = "parse_clear"

    // Auth & cookies
    public static let biliStatus = "bili_status"
    public static let biliLogout = "bili_logout"
    public static let saveBilibiliCookies = "save_bilibili_cookies"
    public static let qrStart = "qr_start"
    public static let qrPoll = "qr_poll"
    public static let cookiesImport = "cookies_import"
    public static let cookiesStatus = "cookies_status"
    public static let cookiesClear = "cookies_clear"
    public static let siteCookiesSave = "site_cookies_save"
    public static let loginsCheck = "logins_check"
    public static let loginTest = "login_test"

    // Core update, version check & help
    public static let coreInfo = "core_info"
    public static let coreLatest = "core_latest"
    public static let coreUpdate = "core_update"
    public static let coreReset = "core_reset"
    public static let appCheck = "app_check"
    public static let helpJSON = "help_json"
}

/// Callback `kind` tokens passed from Python `_ldhost.call(kind, json)` into Swift `HostServices`.
public enum HostCallbackKind {
    public static let cryptoEncrypt = "crypto.encrypt"
    public static let cryptoDecrypt = "crypto.decrypt"
    public static let capsContainerFor = "caps.container_for"
    public static let jsAvailable = "js.available"
    public static let jsEvaluate = "js.evaluate"
    public static let pageFetch = "page.fetch"
    public static let pageWatch = "page.watch"
    public static let postsOpen = "posts.open"
    public static let postsRead = "posts.read"
    public static let postsVerify = "posts.verify"
    public static let postsClose = "posts.close"
    public static let progressDownload = "progress.download"
    public static let progressCoreUpdate = "progress.core_update"
    public static let progressComments = "progress.comments"
    public static let parseNote = "parse.note"
    public static let clipRetry = "clip.retry"
}

// MARK: - Parse & Format Models (PLAN.md §7 / §15.1)

public enum MediaOptionKind: String, Sendable, Equatable, Codable {
    case video
    case audio
    case gallery
    /// A novel.
    case text
}

public struct MediaOption: Identifiable, Sendable, Equatable, Codable {
    public let id: Int
    public let label: String
    public let tag: String
    public let kind: MediaOptionKind
    public let container: String
    public let sizeBytes: Int64?
    public let resolution: Int
    public let streamCount: Int
    public let gallerySaveLabel: String

    public init(
        id: Int,
        label: String,
        container: String,
        sizeBytes: Int64? = nil,
        tag: String? = nil,
        kind: MediaOptionKind = .video,
        resolution: Int = 0,
        streamCount: Int = 1,
        gallerySaveLabel: String = ""
    ) {
        self.id = id
        self.label = label
        self.tag = tag ?? label
        self.kind = kind
        self.container = container
        self.sizeBytes = sizeBytes
        self.resolution = resolution
        self.streamCount = streamCount
        self.gallerySaveLabel = gallerySaveLabel
    }

    /// Compact label matching Android `QualityOpt.short` (drops bitrate when size is known).
    public var shortLabel: String {
        guard let sizeBytes, sizeBytes > 0 else { return label }
        return label
            .components(separatedBy: " · ")
            .filter { !$0.hasSuffix("bps") }
            .joined(separator: " · ")
    }
}

public struct GalleryImageItem: Identifiable, Sendable, Equatable, Codable {
    public let index: Int
    public let thumbnailURL: String
    public let isLivePhoto: Bool
    public let originalURL: String

    public var id: Int { index }

    public init(index: Int, thumbnailURL: String, isLivePhoto: Bool, originalURL: String) {
        self.index = index
        self.thumbnailURL = thumbnailURL
        self.isLivePhoto = isLivePhoto
        self.originalURL = originalURL
    }
}

public struct HistoryHit: Sendable, Equatable, Codable {
    public let quality: String
    public let uri: String
    public let timestamp: Double

    public init(quality: String, uri: String, timestamp: Double) {
        self.quality = quality
        self.uri = uri
        self.timestamp = timestamp
    }
}

public struct CollectionSummary: Sendable, Equatable, Codable {
    public let kind: String
    public let title: String
    public let currentIndex: Int
    public let count: Int
    public let positionLabel: String

    public init(kind: String, title: String, currentIndex: Int, count: Int, positionLabel: String = "") {
        self.kind = kind
        self.title = title
        self.currentIndex = currentIndex
        self.count = count
        self.positionLabel = positionLabel
    }
}

public struct EpisodeExtra: Sendable, Equatable {
    public var workID = ""
    public var subtitle = ""
    public var thumbnail = ""
    public var date = ""
    /// As the site numbers it, for example 第02集.
    public var episode = ""
    public var isImage = false
    public var isPaid = false
    public var isMetadataOnly = false

    public init() {}
}

public struct EpisodeEntry: Identifiable, Sendable, Equatable, Codable {
    public let index: Int
    public let url: String
    public let title: String
    public let durationSeconds: Double
    public let isInvalid: Bool
    public let groupTitle: String
    public let episodeNumber: Int
    public let partNumber: Int
    /// What sites with longer lists add to a row.
    public var extra = EpisodeExtra()

    private enum CodingKeys: String, CodingKey {
        case index, url, title, durationSeconds, isInvalid, groupTitle, episodeNumber, partNumber
    }

    public var id: String { "\(index)-\(url)" }
    /// Names the work when the next page is read. Songs have no link.
    public var seenKey: String { url.isEmpty ? extra.workID : url }
    /// Cannot be added.
    public var isOff: Bool { isInvalid || extra.isPaid || extra.isMetadataOnly || url.isEmpty }

    public init(
        index: Int,
        url: String,
        title: String,
        durationSeconds: Double = 0,
        isInvalid: Bool = false,
        groupTitle: String = "",
        episodeNumber: Int = 0,
        partNumber: Int = 0
    ) {
        self.index = index
        self.url = url
        self.title = title
        self.durationSeconds = durationSeconds
        self.isInvalid = isInvalid
        self.groupTitle = groupTitle
        self.episodeNumber = episodeNumber
        self.partNumber = partNumber
    }
}

public struct EpisodeSource: Identifiable, Sendable, Equatable, Codable {
    public let key: String
    public let label: String
    public let count: Int
    public var kind = ""

    private enum CodingKeys: String, CodingKey { case key, label, count }

    public var id: String { key }

    public init(key: String, label: String, count: Int, kind: String = "") {
        self.key = key
        self.label = label
        self.count = count
        self.kind = kind
    }
}

/// Copies of a card, sheet or queue handle share one Python reference. Ownership
/// is process-local and does not participate in value equality or persistence.
final class ParseResultOwner: Sendable, Equatable {
    static let empty = ParseResultOwner()
    private let release: (@Sendable () -> Void)?

    private init() { release = nil }

    init(runtime: any PythonRuntime, key: String) {
        release = {
            Task.detached(priority: .utility) {
                let args = try PythonBridgeJSON.encode(["key": key])
                _ = try await runtime.call(function: PythonBridgeFunction.releaseResult, argsJSON: args)
            }
        }
    }

    deinit { release?() }

    static func == (_: ParseResultOwner, _: ParseResultOwner) -> Bool { true }
}

public struct PlaylistSheet: Sendable, Equatable, Codable {
    public let key: String
    public let kind: String
    public let title: String
    public let platform: String
    public let uploader: String
    public let label: String
    public let summary: String
    public let currentIndex: Int
    public private(set) var entries: [EpisodeEntry]
    public let episodeCount: Int
    public private(set) var activeSource: String
    public var sources: [EpisodeSource]
    public var extra = PlaylistExtra()

    var parseOwner = ParseResultOwner.empty

    private enum CodingKeys: String, CodingKey {
        case key, kind, title, platform, uploader, label
        case summary, currentIndex, entries, episodeCount, activeSource, sources
    }

    public func switchingSource(to source: String, entries: [EpisodeEntry]) -> Self {
        var copy = self
        copy.activeSource = source
        copy.entries = entries
        return copy
    }

    public mutating func append(_ more: [EpisodeEntry]) { entries += more }

    public init(
        key: String,
        kind: String,
        title: String,
        platform: String = "",
        uploader: String = "",
        label: String = "",
        summary: String = "",
        currentIndex: Int = -1,
        entries: [EpisodeEntry] = [],
        episodeCount: Int = 0,
        activeSource: String = "",
        sources: [EpisodeSource] = []
    ) {
        self.key = key
        self.kind = kind
        self.title = title
        self.platform = platform
        self.uploader = uploader
        self.label = label
        self.summary = summary
        self.currentIndex = currentIndex
        self.entries = entries
        self.episodeCount = episodeCount
        self.activeSource = activeSource
        self.sources = sources
    }
}

public struct ParsedMedia: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    /// Process-local bridge handle. Only videoKey identifies the media across launches.
    public let key: String
    public let videoKey: String?
    public let title: String
    public let platform: String
    public let uploader: String
    public let sourceURL: String
    public let durationSeconds: Double?
    public let coverURL: URL?
    public let options: [MediaOption]
    public let lockedFormatsNote: String
    public let subtitles: [String]
    public let hasDanmaku: Bool
    public let commentCount: Int
    public let historyHits: [HistoryHit]
    public let collection: CollectionSummary?
    public let gallerySummary: String
    public let galleryImages: [GalleryImageItem]

    var parseOwner = ParseResultOwner.empty

    private enum CodingKeys: String, CodingKey {
        case id, key, videoKey, title, platform, uploader
        case sourceURL, durationSeconds, coverURL, options, lockedFormatsNote, subtitles
        case hasDanmaku, commentCount, historyHits, collection, gallerySummary, galleryImages
    }

    public init(
        id: String,
        key: String,
        videoKey: String? = nil,
        title: String,
        platform: String,
        sourceURL: String,
        durationSeconds: Double? = nil,
        coverURL: URL? = nil,
        options: [MediaOption] = [],
        uploader: String = "",
        lockedFormatsNote: String = "",
        subtitles: [String] = [],
        hasDanmaku: Bool = false,
        commentCount: Int = 0,
        historyHits: [HistoryHit] = [],
        collection: CollectionSummary? = nil,
        gallerySummary: String = "",
        galleryImages: [GalleryImageItem] = []
    ) {
        self.id = id
        self.key = key
        self.videoKey = videoKey
        self.title = title
        self.platform = platform
        self.uploader = uploader
        self.sourceURL = sourceURL
        self.durationSeconds = durationSeconds
        self.coverURL = coverURL
        self.options = options
        self.lockedFormatsNote = lockedFormatsNote
        self.subtitles = subtitles
        self.hasDanmaku = hasDanmaku
        self.commentCount = commentCount
        self.historyHits = historyHits
        self.collection = collection
        self.gallerySummary = gallerySummary
        self.galleryImages = galleryImages
    }

    public var isGallery: Bool { !gallerySummary.isEmpty || !galleryImages.isEmpty }
}

/// Top-level result returned by `android_bridge.parse` / `ios_bridge.parse`.
public enum ParseOutcome: Sendable, Equatable {
    case video(ParsedMedia)
    case multipleVideos([ParsedMedia])
    case playlist(PlaylistSheet)
    case videosAndPlaylist([ParsedMedia], PlaylistSheet)
}

/// Action suggested by `app/explain.py` when parsing fails.
public enum ParseErrorAction: String, Sendable, Equatable, Codable {
    case none = ""
    case login
    case loginAgain = "again"
    case maybeLogin = "maybe"
    case importCookies = "import"
    case sniff
}

public struct ParseErrorInfo: Error, Sendable, Equatable, Codable, LocalizedError {
    public let title: String
    public let body: String
    public let actionHint: String?
    public let action: ParseErrorAction
    public let site: String
    public let isDead: Bool
    public let helpTopic: String
    public let isOutdated: Bool
    public let latestError: String
    public let rawLog: String

    public init(
        title: String,
        body: String,
        actionHint: String? = nil,
        action: ParseErrorAction = .none,
        site: String = "",
        isDead: Bool = false,
        helpTopic: String = "",
        isOutdated: Bool = false,
        latestError: String = "",
        rawLog: String = ""
    ) {
        self.title = title
        self.body = body
        self.actionHint = actionHint
        self.action = action
        self.site = site
        self.isDead = isDead
        self.helpTopic = helpTopic
        self.isOutdated = isOutdated
        self.latestError = latestError
        self.rawLog = rawLog
    }

    public var errorDescription: String? { title }
}

public struct CommentFetchOptions: Sendable, Equatable, Codable {
    public var maxMainComments: Int
    public var includeReplies: Bool
    public var includePictures: Bool
    public var exportHTML: Bool
    public var exportCSV: Bool
    public var exportXLSX: Bool
    public var youtubeAPIKey: String

    public init(
        maxMainComments: Int = 200,
        includeReplies: Bool = true,
        includePictures: Bool = true,
        exportHTML: Bool = true,
        exportCSV: Bool = false,
        exportXLSX: Bool = false,
        youtubeAPIKey: String = ""
    ) {
        self.maxMainComments = maxMainComments
        self.includeReplies = includeReplies
        self.includePictures = includePictures
        self.exportHTML = exportHTML
        self.exportCSV = exportCSV
        self.exportXLSX = exportXLSX
        self.youtubeAPIKey = youtubeAPIKey
    }
}

public struct CommentProgress: Sendable, Equatable, Codable {
    public let stage: String
    public let fetchedMain: Int
    public let fetchedSub: Int
    public let fetchedPictures: Int

    public init(stage: String, fetchedMain: Int = 0, fetchedSub: Int = 0, fetchedPictures: Int = 0) {
        self.stage = stage
        self.fetchedMain = fetchedMain
        self.fetchedSub = fetchedSub
        self.fetchedPictures = fetchedPictures
    }
}

public struct CommentFetchResult: Sendable, Equatable, Codable {
    public let key: String
    public let title: String
    public let outputDirectory: String
    public let folderName: String
    public let files: [String: String]
    public let pictureRelativePaths: [String]
    public let mainCount: Int
    public let subCount: Int
    public let pictureCount: Int
    public let stoppedEarly: Bool
    public let notes: [String]

    public init(
        key: String,
        title: String,
        outputDirectory: String,
        folderName: String,
        files: [String: String],
        pictureRelativePaths: [String] = [],
        mainCount: Int = 0,
        subCount: Int = 0,
        pictureCount: Int = 0,
        stoppedEarly: Bool = false,
        notes: [String] = []
    ) {
        self.key = key
        self.title = title
        self.outputDirectory = outputDirectory
        self.folderName = folderName
        self.files = files
        self.pictureRelativePaths = pictureRelativePaths
        self.mainCount = mainCount
        self.subCount = subCount
        self.pictureCount = pictureCount
        self.stoppedEarly = stoppedEarly
        self.notes = notes
    }
}

// MARK: - Download Queue & Task State Machine (PLAN.md §7 / §8 / §15.2)

public enum DownloadStatus: String, Sendable, Equatable, CaseIterable, Codable {
    case queued
    case running
    case backgroundDownloading
    case merging
    case converting
    case burning
    case saving
    case finishing
    case done
    case paused
    case failed
    case cancelled

    public var isActive: Bool {
        switch self {
        case .queued, .running, .backgroundDownloading, .merging, .converting, .burning, .saving, .finishing:
            return true
        case .done, .paused, .failed, .cancelled:
            return false
        }
    }

    /// Local post-processing and saving stages where streams are already downloaded on disk.
    public var isPostProcessing: Bool {
        switch self {
        case .merging, .converting, .burning, .saving:
            return true
        case .queued, .running, .backgroundDownloading, .finishing, .done, .paused, .failed, .cancelled:
            return false
        }
    }

    /// Once in `.finishing`, the main video is already saved; cancellation is disallowed.
    public var isCancellable: Bool {
        isActive && self != .finishing
    }

    public var isTerminal: Bool {
        self == .done || self == .cancelled
    }

    public var isResumable: Bool {
        self == .paused
    }

    public var isRetryable: Bool {
        self == .failed
    }

    public var localizedLabel: String {
        switch self {
        case .queued: return "排队中"
        case .running: return "下载中"
        case .backgroundDownloading: return "后台下载中"
        case .merging: return "合并音视频"
        case .converting: return "转换格式"
        case .burning: return "生成弹幕版"
        case .saving: return "正在保存"
        case .finishing: return "收尾处理"
        case .done: return "已完成"
        case .paused: return "已暂停"
        case .failed: return "下载失败"
        case .cancelled: return "已取消"
        }
    }
}

/// Pure, deterministic state transition table shared by `DownloadQueue`, `BackgroundTransfer`, and unit tests.
public enum DownloadStateMachine {
    public static func canTransition(from current: DownloadStatus, to next: DownloadStatus) -> Bool {
        if current == next { return true }
        switch current {
        case .queued:
            return next == .running || next == .backgroundDownloading || next == .paused || next == .cancelled
        case .running:
            return next == .backgroundDownloading
                || next == .merging || next == .converting || next == .burning || next == .saving
                || next == .paused || next == .failed || next == .cancelled
        case .backgroundDownloading:
            return next == .queued || next == .paused
                || next == .merging || next == .converting || next == .burning || next == .saving
                || next == .failed || next == .cancelled
        case .merging:
            return next == .converting || next == .burning || next == .saving
                || next == .paused || next == .failed || next == .cancelled
        case .converting:
            return next == .burning || next == .saving
                || next == .paused || next == .failed || next == .cancelled
        case .burning:
            return next == .saving || next == .paused || next == .failed || next == .cancelled
        case .saving:
            return next == .finishing || next == .failed || next == .cancelled
        case .finishing:
            // Main file already persisted; never transition to cancelled or paused.
            return next == .done || next == .failed
        case .paused:
            return next == .queued || next == .cancelled
        case .failed:
            return next == .queued || next == .cancelled
        case .done, .cancelled:
            return false
        }
    }

    /// Maps persisted statuses when the app relaunches after process termination (PLAN.md §7).
    public static func statusAfterAppRestart(from persisted: DownloadStatus, hasSavedURI: Bool) -> DownloadStatus {
        switch persisted {
        case .queued, .running, .backgroundDownloading, .merging, .converting, .burning, .saving:
            return .paused
        case .finishing:
            return hasSavedURI ? .done : .paused
        case .done, .paused, .failed, .cancelled:
            return persisted
        }
    }

    /// Whether `Application Support/work/<taskId>` must be preserved when stopping.
    /// `.paused`, `.failed`, and `.backgroundDownloading` preserve `work/<taskId>/` so retries
    /// or background transfers reuse already-downloaded streams without re-downloading.
    public static func preservesWorkDirectory(on status: DownloadStatus, failedDuringDownload: Bool) -> Bool {
        switch status {
        case .paused, .failed, .backgroundDownloading:
            return true
        default:
            return false
        }
    }
}

public enum PauseReason: String, Sendable, Equatable, Codable {
    case user
    case meteredNetwork
    case backgroundSuspended
    case appRestartRecovery
}

public struct TimeRangeSeconds: Sendable, Equatable, Codable {
    public let start: Double
    public let end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public var duration: Double { max(0, end - start) }
}

public struct DownloadFlags: Sendable, Equatable, Codable {
    public var subtitles: Bool
    public var cover: Bool
    public var danmaku: Bool
    public var uploadToCloud: Bool
    // Persist source availability in flags_json for resumed queue jobs.
    var hasDanmakuSource: Bool?
    /// The user's own pause also counts after a restart, where every interrupted task is paused.
    var pausedByUser: Bool?
    public var danmakuFPS: Int
    public var danmakuAreaPercent: Int

    public init(
        subtitles: Bool = false,
        cover: Bool = false,
        danmaku: Bool = false,
        uploadToCloud: Bool = false,
        danmakuFPS: Int = 60,
        danmakuAreaPercent: Int = 75
    ) {
        self.subtitles = subtitles
        self.cover = cover
        self.danmaku = danmaku
        self.uploadToCloud = uploadToCloud
        self.danmakuFPS = danmakuFPS
        self.danmakuAreaPercent = danmakuAreaPercent
    }
}

public struct TaskProgress: Sendable, Equatable, Codable {
    public let taskID: String
    public let fractionCompleted: Double
    public let downloadedBytes: Int64
    public let totalBytes: Int64?
    public let speedBytesPerSecond: Int64
    public let stageLabel: String

    public init(
        taskID: String,
        fractionCompleted: Double,
        downloadedBytes: Int64,
        totalBytes: Int64? = nil,
        speedBytesPerSecond: Int64 = 0,
        stageLabel: String = ""
    ) {
        self.taskID = taskID
        self.fractionCompleted = fractionCompleted
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.speedBytesPerSecond = speedBytesPerSecond
        self.stageLabel = stageLabel
    }
}

/// Persistent row model mirrored in GRDB table `downloads` (PLAN.md §7 / §9 / §15.3).
public struct DownloadTaskRecord: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let mediaKey: String
    public let sourceURL: String
    public let title: String
    public let platform: String
    public let optionIndex: Int
    public let optionLabel: String
    public let savedTag: String?
    public let optionResolution: Int?
    public let status: DownloadStatus
    public let flags: DownloadFlags
    public let clipRange: TimeRangeSeconds?
    public let pickedImageIndices: [Int]?
    public let heldByNetwork: Bool
    public let exemptFromNetworkGuard: Bool
    public let workDirectory: String
    public let downloadedBytes: Int64
    public let totalBytes: Int64?
    public let savedURI: String?
    public let savedWhere: String?
    public let note: String?
    public let errorMessage: String?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String,
        title: String,
        platform: String,
        optionLabel: String,
        status: DownloadStatus,
        flags: DownloadFlags = DownloadFlags(),
        errorMessage: String? = nil,
        createdAt: Date = Date(),
        mediaKey: String = "",
        sourceURL: String = "",
        optionIndex: Int = 0,
        savedTag: String? = nil,
        clipRange: TimeRangeSeconds? = nil,
        pickedImageIndices: [Int]? = nil,
        heldByNetwork: Bool = false,
        exemptFromNetworkGuard: Bool = false,
        workDirectory: String = "",
        downloadedBytes: Int64 = 0,
        totalBytes: Int64? = nil,
        savedURI: String? = nil,
        savedWhere: String? = nil,
        note: String? = nil,
        updatedAt: Date? = nil,
        optionResolution: Int? = nil
    ) {
        self.id = id
        self.mediaKey = mediaKey
        self.sourceURL = sourceURL
        self.title = title
        self.platform = platform
        self.optionIndex = optionIndex
        self.optionLabel = optionLabel
        self.savedTag = savedTag
        self.optionResolution = optionResolution
        self.status = status
        self.flags = flags
        self.clipRange = clipRange
        self.pickedImageIndices = pickedImageIndices
        self.heldByNetwork = heldByNetwork
        self.exemptFromNetworkGuard = exemptFromNetworkGuard
        self.workDirectory = workDirectory
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.savedURI = savedURI
        self.savedWhere = savedWhere
        self.note = note
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    public var needsPhotoConfirmation: Bool {
        status == .failed && errorMessage == MediaSaverError.photoCommitUncertain.localizedDescription
    }

    public func updating(
        status: DownloadStatus? = nil,
        clearError: Bool = false,
        mediaKey: String? = nil,
        optionIndex: Int? = nil,
        savedTag: String? = nil,
        optionResolution: Int? = nil,
        heldByNetwork: Bool? = nil,
        exemptFromNetworkGuard: Bool? = nil,
        downloadedBytes: Int64? = nil,
        totalBytes: Int64? = nil,
        savedURI: String? = nil,
        savedWhere: String? = nil,
        note: String? = nil,
        errorMessage: String? = nil,
        workDirectory: String? = nil,
        pausedByUser: Bool? = nil,
        updatedAt: Date = Date()
    ) -> DownloadTaskRecord {
        var flags = flags
        if let pausedByUser { flags.pausedByUser = pausedByUser ? true : nil }
        return DownloadTaskRecord(
            id: id,
            title: title,
            platform: platform,
            optionLabel: optionLabel,
            status: status ?? self.status,
            flags: flags,
            errorMessage: clearError ? nil : errorMessage ?? self.errorMessage,
            createdAt: createdAt,
            mediaKey: mediaKey ?? self.mediaKey,
            sourceURL: sourceURL,
            optionIndex: optionIndex ?? self.optionIndex,
            savedTag: savedTag ?? self.savedTag,
            clipRange: clipRange,
            pickedImageIndices: pickedImageIndices,
            heldByNetwork: heldByNetwork ?? self.heldByNetwork,
            exemptFromNetworkGuard: exemptFromNetworkGuard ?? self.exemptFromNetworkGuard,
            workDirectory: workDirectory ?? self.workDirectory,
            downloadedBytes: downloadedBytes ?? self.downloadedBytes,
            totalBytes: totalBytes ?? self.totalBytes,
            savedURI: savedURI ?? self.savedURI,
            savedWhere: savedWhere ?? self.savedWhere,
            note: note ?? self.note,
            updatedAt: updatedAt,
            optionResolution: optionResolution ?? self.optionResolution
        )
    }
}

public enum DownloadQueueEvent: Sendable, Equatable {
    case snapshot([DownloadTaskRecord])
    case taskUpdated(DownloadTaskRecord)
    case taskRemoved(String)
    case taskCompleted(DownloadTaskRecord, toastMessage: String)
    case meteredGuardTriggered(pausedCount: Int)
}

// MARK: - Background Handoff & GRDB bg_chunks (PLAN.md §8 / §15.2 / §15.3)

public struct BackgroundChunkRange: Sendable, Equatable, Codable {
    public let streamIndex: Int
    public let startOffset: Int64
    public let endOffset: Int64

    public init(streamIndex: Int, startOffset: Int64, endOffset: Int64) {
        self.streamIndex = streamIndex
        self.startOffset = startOffset
        self.endOffset = endOffset
    }

    public var length: Int64 { max(0, endOffset - startOffset) }
    public var isWholeFile: Bool { endOffset < 0 }
}

public struct HandoffStreamPlan: Sendable, Equatable, Codable {
    public let streamIndex: Int
    public let urlCandidates: [String]
    public let headers: [String: String]
    public let partFilePath: String
    public let stateFilePath: String
    public let totalBytes: Int64
    public let approximateSize: Bool?
    public let maxChunkBytes: Int64
    public let remainingRanges: [BackgroundChunkRange]

    public init(
        streamIndex: Int,
        urlCandidates: [String],
        headers: [String: String],
        partFilePath: String,
        stateFilePath: String,
        totalBytes: Int64,
        approximateSize: Bool? = nil,
        maxChunkBytes: Int64 = 8 * 1024 * 1024,
        remainingRanges: [BackgroundChunkRange]
    ) {
        self.streamIndex = streamIndex
        self.urlCandidates = urlCandidates
        self.headers = headers
        self.partFilePath = partFilePath
        self.stateFilePath = stateFilePath
        self.totalBytes = totalBytes
        self.approximateSize = approximateSize
        self.maxChunkBytes = maxChunkBytes
        self.remainingRanges = remainingRanges
    }
}

public struct HandoffExportPayload: Sendable, Equatable, Codable {
    public let taskID: String
    public let supportsBackgroundHandoff: Bool
    public let reason: String?
    public let streams: [HandoffStreamPlan]
    public let finish: BackgroundFinishPlan?

    public init(
        taskID: String,
        supportsBackgroundHandoff: Bool,
        reason: String? = nil,
        streams: [HandoffStreamPlan] = [],
        finish: BackgroundFinishPlan? = nil
    ) {
        self.taskID = taskID
        self.supportsBackgroundHandoff = supportsBackgroundHandoff
        self.reason = reason
        self.streams = streams
        self.finish = finish
    }
}

public struct HandoffDoneRange: Sendable, Equatable, Codable {
    public let partFilePath: String
    public let startOffset: Int64
    public let endOffset: Int64

    public init(partFilePath: String, startOffset: Int64, endOffset: Int64) {
        self.partFilePath = partFilePath
        self.startOffset = startOffset
        self.endOffset = endOffset
    }
}

public enum BackgroundChunkState: String, Sendable, Equatable, Codable {
    case pending
    case downloading
    case completed
    case reconciled
    case failed
}

/// Persistent row model mirrored in GRDB table `bg_chunks` (PLAN.md §8 / §15.3).
public struct BackgroundChunkRecord: Identifiable, Sendable, Equatable, Codable {
    public let id: Int64
    public let taskID: String
    public let streamIndex: Int
    public let partFilePath: String
    public let startOffset: Int64
    public let endOffset: Int64
    public let state: BackgroundChunkState
    public let localFilePath: String?
    public let sessionTaskIdentifier: Int?
    public let retryCount: Int
    public let updatedAt: Date

    public init(
        id: Int64 = 0,
        taskID: String,
        streamIndex: Int,
        partFilePath: String,
        startOffset: Int64,
        endOffset: Int64,
        state: BackgroundChunkState = .pending,
        localFilePath: String? = nil,
        sessionTaskIdentifier: Int? = nil,
        retryCount: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.streamIndex = streamIndex
        self.partFilePath = partFilePath
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.state = state
        self.localFilePath = localFilePath
        self.sessionTaskIdentifier = sessionTaskIdentifier
        self.retryCount = retryCount
        self.updatedAt = updatedAt
    }

    public var isWholeFile: Bool { endOffset < 0 }
}

// MARK: - Storage Locations & Preferences (PLAN.md §9 / §15.3)

public enum SaveDestination: String, Sendable, Equatable, CaseIterable, Codable {
    case photos
    case files
    case both

    public var displayName: String {
        switch self {
        case .photos: return "相册"
        case .files: return "「文件」App"
        case .both: return "相册 + 文件"
        }
    }
}

public enum ExtraFileCategory: String, Sendable, Equatable, CaseIterable, Codable {
    case pan = "网盘"
    case video = "视频"
    case subtitles = "字幕"
    case danmaku = "弹幕"
    case comments = "评论"
    case covers = "封面"
    case novels = "小说"
}

public enum CodecPreference: String, Sendable, Equatable, CaseIterable, Codable {
    case compat
    case quality
    case best
    case h264
    case h265
    case av1

    public var displayName: String {
        switch self {
        case .compat: return "兼容优先（H.264）"
        case .quality: return "体积优先（H.265 / AV1）"
        case .best: return "画质优先"
        case .h264: return "仅 H.264"
        case .h265: return "优先 H.265"
        case .av1: return "优先 AV1"
        }
    }
}

/// Canonical iOS sandbox directory contract shared across Python, Go, GRDB, and Library (PLAN.md §9 / §15.3).
public struct StoragePaths: Sendable, Equatable {
    public let applicationSupport: URL
    public let documents: URL
    public let caches: URL

    public init(applicationSupport: URL, documents: URL, caches: URL) {
        self.applicationSupport = applicationSupport
        self.documents = documents
        self.caches = caches
    }

    public static func live(fileManager: FileManager = .default) -> StoragePaths {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ApplicationSupport", isDirectory: true)
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Documents", isDirectory: true)
        let cache = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Caches", isDirectory: true)
        return StoragePaths(applicationSupport: appSupport, documents: docs, caches: cache)
    }

    public static func temporary(root: URL) -> StoragePaths {
        StoragePaths(
            applicationSupport: root.appendingPathComponent("AppSupport", isDirectory: true),
            documents: root.appendingPathComponent("Documents", isDirectory: true),
            caches: root.appendingPathComponent("Caches", isDirectory: true)
        )
    }

    /// Passed to `android_bridge.init(files_dir, ...)` so `APPDATA` maps `app/config.DATA` to `VideoDownloader/`.
    public var pythonAppDataRoot: URL { applicationSupport }
    public var pythonVideoDownloaderDir: URL { applicationSupport.appendingPathComponent("VideoDownloader", isDirectory: true) }
    public var pythonHistoryDB: URL { applicationSupport.appendingPathComponent("history.db", isDirectory: false) }
    /// Written by `ios_bridge.py` when a damaged history was set aside; exists until the user has seen the message.
    public var pythonHistoryNotice: URL { applicationSupport.appendingPathComponent("history.db.lost-notice", isDirectory: false) }
    public var pythonCookiesDir: URL { applicationSupport.appendingPathComponent("cookies", isDirectory: true) }
    public var panDataDir: URL { applicationSupport.appendingPathComponent("pan", isDirectory: true) }
    public var iosDatabaseURL: URL { applicationSupport.appendingPathComponent("ios.sqlite", isDirectory: false) }
    public var workRootDir: URL { applicationSupport.appendingPathComponent("work", isDirectory: true) }
    public var documentsVisibleRoot: URL { documents.appendingPathComponent("链接解析下载器", isDirectory: true) }
    public var pythonTempDir: URL { caches.appendingPathComponent("tmp", isDirectory: true) }

    public func workDirectory(forTaskID taskID: String) -> URL {
        workRootDir.appendingPathComponent(taskID, isDirectory: true)
    }

    public func backgroundChunksDirectory(forTaskID taskID: String) -> URL {
        workDirectory(forTaskID: taskID).appendingPathComponent("bg", isDirectory: true)
    }

    public func documentsCategoryDir(_ category: ExtraFileCategory) -> URL {
        documentsVisibleRoot.appendingPathComponent(category.rawValue, isDirectory: true)
    }

    /// iOS can move the app's container, for example on an update, so an absolute path saved earlier may
    /// point into a folder that no longer exists. Finds the part below `directory` and puts it under the
    /// current one. Anything that was not saved below `directory` comes back unchanged.
    static func relocated(_ path: String, into directory: URL) -> String {
        let marker = "/\(directory.deletingLastPathComponent().lastPathComponent)/\(directory.lastPathComponent)/"
        guard !path.hasPrefix(directory.path + "/"), let match = path.range(of: marker) else { return path }
        let rest = String(path[match.upperBound...])
        guard !rest.isEmpty, !rest.split(separator: "/").contains("..") else { return path }
        return directory.appendingPathComponent(rest, isDirectory: false).path
    }

    /// A saved `file://` URI or plain path of a file under `documentsVisibleRoot`; other URIs are unchanged.
    func relocatedSavedURI(_ uri: String) -> String {
        if uri.hasPrefix("/") { return Self.relocated(uri, into: documentsVisibleRoot) }
        guard let url = URL(string: uri), url.isFileURL else { return uri }
        let path = Self.relocated(url.path, into: documentsVisibleRoot)
        return path == url.path ? uri : URL(fileURLWithPath: path, isDirectory: false).absoluteString
    }

    static func isFolderName(_ id: String) -> Bool {
        !id.isEmpty && id != "." && id != ".." && !id.contains("/")
    }

    /// The task's work folder, only when it is certain that it belongs to this task alone. A damaged row can
    /// name another task's folder or one outside `work`; such a folder must not be deleted.
    func ownedWorkDirectory(for record: DownloadTaskRecord) -> URL? {
        let expected = workDirectory(forTaskID: record.id)
        return Self.isFolderName(record.id) && record.workDirectory == expected.path ? expected : nil
    }

    func relocated(_ record: DownloadTaskRecord) -> DownloadTaskRecord {
        let current = workDirectory(forTaskID: record.id).path
        let isWorkDirectory = Self.isFolderName(record.id) && record.workDirectory.hasSuffix("/work/\(record.id)")
        return record.updating(
            savedURI: record.savedURI.map(relocatedSavedURI),
            workDirectory: isWorkDirectory ? current : record.workDirectory,
            updatedAt: record.updatedAt
        )
    }

    /// Keychain service and account names (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
    public enum Keychain {
        public static let service = "io.github.klaragraff.linkdownloader"
        public static let pythonCryptoKeyAccount = "crypto.aes256.key"
        public static let panEngineKeyAccount = "pan.engine.key"
        public static let telegramAPICredsAccount = "telegram.api.creds"
    }
}

public struct AppPreferences: Sendable, Equatable, Codable {
    public var nickname: String
    public var themeRawValue: String
    public var oledDark: Bool
    public var codecPreference: CodecPreference
    public var showHDR: Bool
    public var connectionsPerFile: Int
    public var maxConcurrentDownloads: Int
    public var saveDestination: SaveDestination
    public var meteredPolicy: MeteredNetworkPolicy
    public var defaultDownloadFlags: DownloadFlags
    public var avatarFilename: String?
    public var proxyURL: String

    private enum CodingKeys: String, CodingKey {
        case nickname
        case themeRawValue
        case oledDark
        case codecPreference
        case showHDR
        case connectionsPerFile
        case maxConcurrentDownloads
        case saveDestination
        case meteredPolicy
        case defaultDownloadFlags
        case avatarFilename
        case proxyURL
    }

    public init(
        nickname: String = "",
        themeRawValue: String = "system",
        oledDark: Bool = false,
        codecPreference: CodecPreference = .compat,
        showHDR: Bool = true,
        connectionsPerFile: Int = 8,
        maxConcurrentDownloads: Int = 2,
        saveDestination: SaveDestination = .photos,
        meteredPolicy: MeteredNetworkPolicy = .ask,
        defaultDownloadFlags: DownloadFlags = DownloadFlags(subtitles: true),
        avatarFilename: String? = nil,
        proxyURL: String = ""
    ) {
        self.nickname = nickname
        self.themeRawValue = themeRawValue
        self.oledDark = oledDark
        self.codecPreference = codecPreference
        self.showHDR = showHDR
        self.connectionsPerFile = min(max(connectionsPerFile, 1), 32)
        self.maxConcurrentDownloads = min(max(maxConcurrentDownloads, 1), 3)
        self.saveDestination = saveDestination
        self.meteredPolicy = meteredPolicy
        self.defaultDownloadFlags = defaultDownloadFlags
        self.avatarFilename = avatarFilename
        self.proxyURL = proxyURL
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            nickname: try container.decodeIfPresent(String.self, forKey: .nickname) ?? "",
            themeRawValue: try container.decodeIfPresent(String.self, forKey: .themeRawValue) ?? "system",
            oledDark: try container.decodeIfPresent(Bool.self, forKey: .oledDark) ?? false,
            codecPreference: try container.decodeIfPresent(CodecPreference.self, forKey: .codecPreference) ?? .compat,
            showHDR: try container.decodeIfPresent(Bool.self, forKey: .showHDR) ?? true,
            connectionsPerFile: try container.decodeIfPresent(Int.self, forKey: .connectionsPerFile) ?? 8,
            maxConcurrentDownloads: try container.decodeIfPresent(Int.self, forKey: .maxConcurrentDownloads) ?? 2,
            saveDestination: try container.decodeIfPresent(SaveDestination.self, forKey: .saveDestination) ?? .photos,
            meteredPolicy: try container.decodeIfPresent(MeteredNetworkPolicy.self, forKey: .meteredPolicy) ?? .ask,
            defaultDownloadFlags: try container.decodeIfPresent(DownloadFlags.self, forKey: .defaultDownloadFlags) ?? DownloadFlags(subtitles: true),
            avatarFilename: try container.decodeIfPresent(String.self, forKey: .avatarFilename),
            proxyURL: try container.decodeIfPresent(String.self, forKey: .proxyURL) ?? ""
        )
    }
}

// MARK: - Library, History & Sections (PLAN.md §7 / §9 / §15.4)

public enum SectionKind: String, Sendable, Equatable, CaseIterable, Codable {
    case video
    case pan
}

public struct LibrarySection: Identifiable, Sendable, Equatable, Codable {
    public let id: Int64
    public let name: String
    public let iconName: String
    public let kind: SectionKind
    public let itemCount: Int
    public let isBuiltin: Bool
    public let isHidden: Bool

    public init(
        id: Int64,
        name: String,
        iconName: String,
        kind: SectionKind,
        itemCount: Int,
        isBuiltin: Bool = false,
        isHidden: Bool = false
    ) {
        self.id = id
        self.name = name
        self.iconName = iconName
        self.kind = kind
        self.itemCount = itemCount
        self.isBuiltin = isBuiltin
        self.isHidden = isHidden
    }
}

public struct HistoryItem: Identifiable, Sendable, Equatable, Codable {
    public let id: Int64
    public let title: String
    public let originalTitle: String
    public let platform: String
    public let uploader: String
    public let quality: String
    public let sourceURL: String
    public let savedURI: String
    public let sizeBytes: Int64
    public let createdAt: Date
    public let sectionID: Int64?
    public let kind: SectionKind
    public let itemCount: Int
    public let exists: Bool

    public init(
        id: Int64,
        title: String,
        platform: String,
        sourceURL: String,
        savedURI: String,
        sizeBytes: Int64,
        createdAt: Date = Date(),
        sectionID: Int64? = nil,
        exists: Bool = true,
        originalTitle: String? = nil,
        uploader: String = "",
        quality: String = "",
        kind: SectionKind = .video,
        itemCount: Int = 0
    ) {
        self.id = id
        self.title = title
        self.originalTitle = originalTitle ?? title
        self.platform = platform
        self.uploader = uploader
        self.quality = quality
        self.sourceURL = sourceURL
        self.savedURI = savedURI
        self.sizeBytes = sizeBytes
        self.createdAt = createdAt
        self.sectionID = sectionID
        self.kind = kind
        self.itemCount = itemCount
        self.exists = exists
    }
}

public struct ParseRecord: Identifiable, Sendable, Equatable, Codable {
    public let id: Int64
    public let kind: SectionKind
    public let parseKey: String
    public let title: String
    public let originalTitle: String
    public let platform: String
    public let uploader: String
    public let sourceURL: String
    public let summaryInfo: String
    public let count: Int
    public let sizeBytes: Int64
    public let createdAt: Date
    public let sectionID: Int64?

    public init(
        id: Int64,
        kind: SectionKind,
        parseKey: String,
        title: String,
        originalTitle: String? = nil,
        platform: String,
        uploader: String = "",
        sourceURL: String,
        summaryInfo: String = "",
        count: Int = 0,
        sizeBytes: Int64 = 0,
        createdAt: Date = Date(),
        sectionID: Int64? = nil
    ) {
        self.id = id
        self.kind = kind
        self.parseKey = parseKey
        self.title = title
        self.originalTitle = originalTitle ?? title
        self.platform = platform
        self.uploader = uploader
        self.sourceURL = sourceURL
        self.summaryInfo = summaryInfo
        self.count = count
        self.sizeBytes = sizeBytes
        self.createdAt = createdAt
        self.sectionID = sectionID
    }
}

public struct ParseRecordCounts: Sendable, Equatable, Codable {
    public let all: Int
    public let video: Int
    public let pan: Int
    public let downloads: Int

    public init(all: Int = 0, video: Int = 0, pan: Int = 0, downloads: Int = 0) {
        self.all = all
        self.video = video
        self.pan = pan
        self.downloads = downloads
    }
}

public struct HistoryDetailRow: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let label: String
    public let value: String
    public let kind: String

    public init(label: String, value: String, kind: String = "") {
        self.id = "\(label)-\(kind)"
        self.label = label
        self.value = value
        self.kind = kind
    }
}

/// One saved file or Photos item, kept with its history record. The names match the Android app's
/// `SavedOutput`: both write to the same history code.
public struct SavedOutput: Sendable, Equatable, Codable {
    public enum Role: String, Sendable, Codable {
        case main
        /// The second copy in Files when a video goes to both places.
        case copy
        case image
    }

    public let uri: String
    public let role: Role
    public let format: String
    /// Position in a post with several pictures, from 1; 0 for a video.
    public let number: Int
    /// Tells a file apart from a later one with the same name. Empty for Photos items, whose URI is unique.
    public let identity: String

    public init(uri: String, role: Role, format: String, number: Int = 0) {
        self.uri = uri
        self.role = role
        self.format = format
        self.number = number
        identity = uri.hasPrefix("photos://") ? "" : Self.fileIdentity(uri) ?? ""
    }

    /// Name, inode and creation time: independent of the app's container, which iOS can move.
    static func fileIdentity(_ uri: String) -> String? {
        guard let url = URL(string: uri), url.isFileURL,
              let info = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = info[.systemFileNumber] as? NSNumber, let created = info[.creationDate] as? Date else { return nil }
        return "\(url.lastPathComponent):\(inode):\(created.timeIntervalSince1970)"
    }
}

public struct SavedMediaResult: Sendable, Equatable, Codable {
    public let primaryURI: String
    public let secondaryFileURL: URL?
    public let locationDescription: String
    public let fileSizeBytes: Int64
    /// Everything this save wrote, in order. Nil when the saver does not say.
    public let outputs: [SavedOutput]?

    public init(
        primaryURI: String,
        secondaryFileURL: URL? = nil,
        locationDescription: String,
        fileSizeBytes: Int64,
        outputs: [SavedOutput]? = nil
    ) {
        self.outputs = outputs
        self.primaryURI = primaryURI
        self.secondaryFileURL = secondaryFileURL
        self.locationDescription = locationDescription
        self.fileSizeBytes = fileSizeBytes
    }
}

public struct LivePhotoPairPath: Sendable, Equatable, Codable {
    public let photoURL: URL
    public let videoURL: URL

    public init(photoURL: URL, videoURL: URL) {
        self.photoURL = photoURL
        self.videoURL = videoURL
    }
}

public enum ResolvedMediaAsset: Sendable, Equatable {
    case photoLibrary(localIdentifier: String)
    case localFile(URL)
    case missing
}

// MARK: - Network Guard (PLAN.md §8 / §15.2)

public enum NetworkPathState: String, Sendable, Equatable, Codable {
    case wifi
    case cellular
    case constrained
    case offline
}

public enum MeteredNetworkPolicy: String, Sendable, Equatable, CaseIterable, Codable {
    case ask
    case allow
    case wifiOnly
}

// MARK: - Auth & Cookies (PLAN.md §10 / M8 / §15.1)

public struct BiliAccountStatus: Sendable, Equatable, Codable {
    public let loggedIn: Bool
    public let name: String
    public let isVIP: Bool
    public let vipLabel: String
    public let expired: Bool
    public let offline: Bool
    public let errorMessage: String?

    public init(
        loggedIn: Bool = false,
        name: String = "",
        isVIP: Bool = false,
        vipLabel: String = "",
        expired: Bool = false,
        offline: Bool = false,
        errorMessage: String? = nil
    ) {
        self.loggedIn = loggedIn
        self.name = name
        self.isVIP = isVIP
        self.vipLabel = vipLabel
        self.expired = expired
        self.offline = offline
        self.errorMessage = errorMessage
    }
}

public enum QRLoginPollState: String, Sendable, Equatable, Codable {
    case waiting
    case scanned
    case expired
    case success
    case error
}

public struct QRLoginPollStatus: Sendable, Equatable, Codable {
    public let state: QRLoginPollState
    public let message: String
    public let account: BiliAccountStatus?

    public init(state: QRLoginPollState, message: String = "", account: BiliAccountStatus? = nil) {
        self.state = state
        self.message = message
        self.account = account
    }
}

public struct CookieSiteStatus: Identifiable, Sendable, Equatable, Codable {
    public let site: String
    public let displayName: String
    public let cookieCount: Int
    public let ageDays: Int
    public let expiresUnixSeconds: Int64

    public var id: String { site }

    public var isExpired: Bool {
        expiresUnixSeconds > 0 && Double(expiresUnixSeconds) < Date().timeIntervalSince1970
    }

    public init(site: String, displayName: String, cookieCount: Int, ageDays: Int, expiresUnixSeconds: Int64 = 0) {
        self.site = site
        self.displayName = displayName
        self.cookieCount = cookieCount
        self.ageDays = ageDays
        self.expiresUnixSeconds = expiresUnixSeconds
    }
}

public enum LoginCheckState: String, Sendable, Equatable, Codable {
    case ok
    case bad
    case saved
}

public struct LoginCheckResult: Sendable, Equatable, Codable {
    public let state: LoginCheckState
    public let text: String
    public let offline: Bool

    public init(state: LoginCheckState, text: String, offline: Bool = false) {
        self.state = state
        self.text = text
        self.offline = offline
    }
}

public struct WebLoginSitePreset: Identifiable, Hashable, Sendable, Codable {
    public let site: String
    public let displayName: String
    public let loginURL: URL

    public var id: String { site }

    public init(site: String, displayName: String, loginURL: URL) {
        self.site = site
        self.displayName = displayName
        self.loginURL = loginURL
    }

    public static let presets: [WebLoginSitePreset] = [
        WebLoginSitePreset(site: "bilibili.com", displayName: "B站", loginURL: URL(string: "https://passport.bilibili.com/login")!),
        WebLoginSitePreset(site: "x.com", displayName: "X (Twitter)", loginURL: URL(string: "https://x.com/i/flow/login")!),
        WebLoginSitePreset(site: "douyin.com", displayName: "抖音", loginURL: URL(string: "https://www.douyin.com/")!),
        WebLoginSitePreset(site: "xiaohongshu.com", displayName: "小红书", loginURL: URL(string: "https://www.xiaohongshu.com/")!),
        WebLoginSitePreset(site: "weibo.com", displayName: "微博", loginURL: URL(string: "https://m.weibo.cn/")!),
        WebLoginSitePreset(site: "tencent.com", displayName: "腾讯元宝（视频号）", loginURL: URL(string: "https://yuanbao.tencent.com/")!)
    ]
}

// MARK: - Core Update, App Version & Help (PLAN.md §10 / M11)

public enum CoreUpdateChannel: String, Sendable, Equatable, CaseIterable, Codable {
    case stable
    case nightly

    public var displayName: String {
        switch self {
        case .stable: return "稳定版"
        case .nightly: return "预览版"
        }
    }
}

public struct CoreUpdateInfo: Sendable, Equatable, Codable {
    public let currentVersion: String
    public let bundledVersion: String
    public let downloadedVersion: String
    public let isOverrideActive: Bool
    public let overrideError: String?

    public init(
        currentVersion: String,
        bundledVersion: String,
        downloadedVersion: String = "",
        isOverrideActive: Bool = false,
        overrideError: String? = nil
    ) {
        self.currentVersion = currentVersion
        self.bundledVersion = bundledVersion
        self.downloadedVersion = downloadedVersion
        self.isOverrideActive = isOverrideActive
        self.overrideError = overrideError
    }
}

public struct CoreLatestCheck: Sendable, Equatable, Codable {
    public let latestVersion: String
    public let hasUpdate: Bool
    public let isUpToDate: Bool

    public init(latestVersion: String, hasUpdate: Bool, isUpToDate: Bool) {
        self.latestVersion = latestVersion
        self.hasUpdate = hasUpdate
        self.isUpToDate = isUpToDate
    }
}

public struct CoreUpdateResult: Sendable, Equatable, Codable {
    public let oldVersion: String
    public let newVersion: String
    public let updated: Bool
    public let pendingRestart: Bool

    public init(oldVersion: String, newVersion: String, updated: Bool, pendingRestart: Bool) {
        self.oldVersion = oldVersion
        self.newVersion = newVersion
        self.updated = updated
        self.pendingRestart = pendingRestart
    }
}

public struct AppReleaseNoteSection: Sendable, Equatable, Codable {
    public let title: String
    public let items: [String]

    public init(title: String = "", items: [String]) {
        self.title = title
        self.items = items
    }
}

public enum AppVersionFormatter {
    /// CFBundleVersion identifies an iOS build, independently of the public Apple release.
    public static func canonicalVersion(shortVersion: String, buildVersion: String?) -> String {
        let trimmedShort = stripLeadingV(shortVersion)
        guard !trimmedShort.isEmpty else { return "" }
        if trimmedShort.range(of: #"-(?:apple|ios|mac)\.\d+\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return trimmedShort
        }
        if let rawBuild = buildVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawBuild.isEmpty,
           let buildNumber = Int(rawBuild),
           buildNumber > 0 {
            return "\(trimmedShort) (\(buildNumber))"
        }
        return trimmedShort
    }

    /// Formats a running app's version for UI display with a leading `"v"` (e.g. `"v2.9.3 (7)"`).
    public static func displayVersion(shortVersion: String, buildVersion: String?) -> String {
        let canonical = canonicalVersion(shortVersion: shortVersion, buildVersion: buildVersion)
        return canonical.isEmpty ? "" : "v\(canonical)"
    }

    /// Formats any release version string for UI display with a single leading `"v"`.
    public static func displayVersion(_ version: String) -> String {
        let trimmed = stripLeadingV(version)
        return trimmed.isEmpty ? "" : "v\(trimmed)"
    }

    private static func stripLeadingV(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }
}

public struct AppReleaseInfo: Sendable, Equatable, Codable {
    public static let defaultReleasesURL = URL(
        string: "https://github.com/KlaraGraff/link-downloader/releases/latest"
    )!

    public let version: String
    public let pageURL: URL?
    public let notes: String
    public let sections: [AppReleaseNoteSection]
    public let publishedAt: String

    public init(
        version: String,
        pageURL: URL? = nil,
        notes: String = "",
        sections: [AppReleaseNoteSection] = [],
        publishedAt: String = ""
    ) {
        self.version = version
        self.pageURL = pageURL
        self.notes = notes
        self.sections = sections
        self.publishedAt = publishedAt
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case pageURL
        case notes
        case sections
        case publishedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        pageURL = try container.decodeIfPresent(URL.self, forKey: .pageURL)
        notes = try container.decodeIfPresent(String.self, forKey: .notes) ?? ""
        sections = try container.decodeIfPresent([AppReleaseNoteSection].self, forKey: .sections) ?? []
        publishedAt = try container.decodeIfPresent(String.self, forKey: .publishedAt) ?? ""
    }

    public var hasNewVersion: Bool { !version.isEmpty }

    public var publishedDate: Date? {
        Self.parsePublishedDate(publishedAt, timeZone: .autoupdatingCurrent)
    }

    public func formattedPublishedDate(
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String? {
        let trimmed = publishedAt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let date = Self.parsePublishedDate(trimmed, timeZone: timeZone) else { return trimmed }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        calendar.timeZone = timeZone
        let style = Date.FormatStyle(
            date: .abbreviated,
            time: .omitted,
            locale: locale,
            calendar: calendar,
            timeZone: timeZone
        )
        return date.formatted(style)
    }

    private static func parsePublishedDate(_ raw: String, timeZone: TimeZone) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
            return date
        }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(trimmed) {
            return date
        }
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 3,
           parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
           let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
           (1...12).contains(month), (1...31).contains(day) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            var components = DateComponents()
            components.year = year
            components.month = month
            components.day = day
            components.hour = 12
            return calendar.date(from: components)
        }
        return nil
    }
}

public struct HelpGuideEntry: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let title: String
    public let body: String

    public init(title: String, body: String) {
        self.id = title
        self.title = title
        self.body = body
    }
}

public struct HelpGuideContent: Sendable, Equatable, Codable {
    public let tour: [HelpGuideEntry]
    public let usage: [HelpGuideEntry]
    public let faq: [HelpGuideEntry]

    public init(tour: [HelpGuideEntry] = [], usage: [HelpGuideEntry] = [], faq: [HelpGuideEntry] = []) {
        self.tour = tour
        self.usage = usage
        self.faq = faq
    }
}

// MARK: - Clip & Danmaku Bridge Payloads (PLAN.md §5.4 / §15.1)

public enum ClipStreamKind: String, Sendable, Equatable, Codable {
    case video
    case audio
    case both
}

public enum ClipStreamSourceDescriptor: Sendable, Equatable, Codable {
    case remoteReader(kind: ClipStreamKind, readerID: Int, totalBytes: Int64)
    case localFragmentedFile(kind: ClipStreamKind, filePath: String, startOffsetSeconds: Double)
}

public struct ClipPrepareResult: Sendable, Equatable, Codable {
    public let title: String
    public let tag: String
    public let optionIndex: Int
    public let fileExtension: String
    public let note: String
    public let streams: [ClipStreamSourceDescriptor]

    public init(
        title: String,
        tag: String,
        optionIndex: Int,
        fileExtension: String,
        note: String = "",
        streams: [ClipStreamSourceDescriptor] = []
    ) {
        self.title = title
        self.tag = tag
        self.optionIndex = optionIndex
        self.fileExtension = fileExtension
        self.note = note
        self.streams = streams
    }
}

public struct DanmakuPrepareResult: Sendable, Equatable, Codable {
    public let xmlPath: String
    public let layoutJSONPath: String
    public let itemCount: Int

    public init(xmlPath: String, layoutJSONPath: String, itemCount: Int) {
        self.xmlPath = xmlPath
        self.layoutJSONPath = layoutJSONPath
        self.itemCount = itemCount
    }
}

// MARK: - Distribution Variant (PLAN.md §14)

/// Build-time distribution channel controlling App Review compliance gates (App Review 2.5.2 / §14).
public enum DistributionVariant: String, Sendable, Equatable, CaseIterable, Codable {
    case sideload
    case testflight

    /// Compile-time default resolved from Swift active compilation conditions (`LD_DISTRIBUTION_TESTFLIGHT`).
    public static var current: DistributionVariant {
        #if LD_DISTRIBUTION_TESTFLIGHT
        return .testflight
        #else
        return .sideload
        #endif
    }

    /// App Review 2.5.2 forbids downloading and executing new interpreted/executable code
    /// (online yt-dlp parser-core updates). Bundled yt-dlp remains fully enabled.
    public var allowsOnlineCoreUpdate: Bool {
        self == .sideload
    }

    /// Sideload-only AltStore / SideStore / GitHub IPA self-update prompts are hidden in TestFlight builds.
    public var allowsSideloadAppUpdateCheck: Bool {
        self == .sideload
    }

    public var displayName: String {
        switch self {
        case .sideload:
            return "侧载版"
        case .testflight:
            return "TestFlight 版"
        }
    }
}
