import Foundation

public struct RuntimeDiagnostics: Sendable, Equatable {
    public let pythonVersion: String
    public let ytdlpVersion: String
    public let extractorCount: Int
    public let preloadDurationMs: Int
    public let isReady: Bool

    public init(
        pythonVersion: String,
        ytdlpVersion: String,
        extractorCount: Int,
        preloadDurationMs: Int,
        isReady: Bool
    ) {
        self.pythonVersion = pythonVersion
        self.ytdlpVersion = ytdlpVersion
        self.extractorCount = extractorCount
        self.preloadDurationMs = preloadDurationMs
        self.isReady = isReady
    }
}

public struct MediaOption: Identifiable, Sendable, Equatable {
    public let id: Int
    public let label: String
    public let container: String
    public let sizeBytes: Int64?

    public init(id: Int, label: String, container: String, sizeBytes: Int64? = nil) {
        self.id = id
        self.label = label
        self.container = container
        self.sizeBytes = sizeBytes
    }
}

public struct ParsedMedia: Identifiable, Sendable, Equatable {
    public let id: String
    public let key: String
    public let title: String
    public let platform: String
    public let sourceURL: String
    public let durationSeconds: Double?
    public let coverURL: URL?
    public let options: [MediaOption]

    public init(
        id: String,
        key: String,
        title: String,
        platform: String,
        sourceURL: String,
        durationSeconds: Double? = nil,
        coverURL: URL? = nil,
        options: [MediaOption] = []
    ) {
        self.id = id
        self.key = key
        self.title = title
        self.platform = platform
        self.sourceURL = sourceURL
        self.durationSeconds = durationSeconds
        self.coverURL = coverURL
        self.options = options
    }
}

public struct ParseErrorInfo: Error, Sendable, Equatable {
    public let title: String
    public let body: String
    public let actionHint: String?

    public init(title: String, body: String, actionHint: String? = nil) {
        self.title = title
        self.body = body
        self.actionHint = actionHint
    }
}

public enum DownloadStatus: String, Sendable, Equatable, CaseIterable {
    case queued
    case running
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
        case .queued, .running, .merging, .converting, .burning, .saving, .finishing:
            return true
        case .done, .paused, .failed, .cancelled:
            return false
        }
    }
}

public struct DownloadFlags: Sendable, Equatable {
    public var subtitles: Bool
    public var cover: Bool
    public var danmaku: Bool

    public init(subtitles: Bool = false, cover: Bool = false, danmaku: Bool = false) {
        self.subtitles = subtitles
        self.cover = cover
        self.danmaku = danmaku
    }
}

public struct TaskProgress: Sendable, Equatable {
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

public struct DownloadTaskRecord: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let platform: String
    public let optionLabel: String
    public let status: DownloadStatus
    public let flags: DownloadFlags
    public let errorMessage: String?
    public let createdAt: Date

    public init(
        id: String,
        title: String,
        platform: String,
        optionLabel: String,
        status: DownloadStatus,
        flags: DownloadFlags = DownloadFlags(),
        errorMessage: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.platform = platform
        self.optionLabel = optionLabel
        self.status = status
        self.flags = flags
        self.errorMessage = errorMessage
        self.createdAt = createdAt
    }
}

public enum SectionKind: String, Sendable, Equatable, CaseIterable {
    case video
    case pan
}

public struct LibrarySection: Identifiable, Sendable, Equatable {
    public let id: Int64
    public let name: String
    public let iconName: String
    public let kind: SectionKind
    public let itemCount: Int

    public init(id: Int64, name: String, iconName: String, kind: SectionKind, itemCount: Int) {
        self.id = id
        self.name = name
        self.iconName = iconName
        self.kind = kind
        self.itemCount = itemCount
    }
}

public struct HistoryItem: Identifiable, Sendable, Equatable {
    public let id: Int64
    public let title: String
    public let platform: String
    public let sourceURL: String
    public let savedURI: String
    public let sizeBytes: Int64
    public let createdAt: Date
    public let sectionID: Int64?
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
        exists: Bool = true
    ) {
        self.id = id
        self.title = title
        self.platform = platform
        self.sourceURL = sourceURL
        self.savedURI = savedURI
        self.sizeBytes = sizeBytes
        self.createdAt = createdAt
        self.sectionID = sectionID
        self.exists = exists
    }
}

public enum NetworkPathState: String, Sendable, Equatable {
    case wifi
    case cellular
    case constrained
    case offline
}

public enum MeteredNetworkPolicy: String, Sendable, Equatable, CaseIterable {
    case ask
    case allow
    case wifiOnly
}

public struct BackgroundChunkRange: Sendable, Equatable {
    public let streamIndex: Int
    public let startOffset: Int64
    public let endOffset: Int64

    public init(streamIndex: Int, startOffset: Int64, endOffset: Int64) {
        self.streamIndex = streamIndex
        self.startOffset = startOffset
        self.endOffset = endOffset
    }
}
