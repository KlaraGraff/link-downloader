import Foundation

public enum PanProvider: String, Sendable, Equatable, CaseIterable {
    case baidu
    case quark
    case cloud123
    case mega
    case pikpak
    case torrent
    case telegram

    public var displayName: String {
        switch self {
        case .baidu: return "百度网盘"
        case .quark: return "夸克网盘"
        case .cloud123: return "123云盘"
        case .mega: return "Mega"
        case .pikpak: return "PikPak"
        case .torrent: return "BT 种子"
        case .telegram: return "Telegram"
        }
    }
}

public struct PanDetectResult: Sendable, Equatable {
    public let provider: PanProvider
    public let normalizedURL: String
    public let extractionCode: String?

    public init(provider: PanProvider, normalizedURL: String, extractionCode: String? = nil) {
        self.provider = provider
        self.normalizedURL = normalizedURL
        self.extractionCode = extractionCode
    }
}

public struct PanShareEntry: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let isDirectory: Bool
    public let sizeBytes: Int64

    public init(id: String, name: String, isDirectory: Bool, sizeBytes: Int64) {
        self.id = id
        self.name = name
        self.isDirectory = isDirectory
        self.sizeBytes = sizeBytes
    }
}

public enum PanTaskStatus: String, Sendable, Equatable {
    case queued
    case running
    case paused
    case done
    case failed
}

public struct PanTask: Identifiable, Sendable, Equatable {
    public let id: String
    public let provider: PanProvider
    public let name: String
    public let status: PanTaskStatus
    public let downloadedBytes: Int64
    public let totalBytes: Int64

    public init(
        id: String,
        provider: PanProvider,
        name: String,
        status: PanTaskStatus,
        downloadedBytes: Int64,
        totalBytes: Int64
    ) {
        self.id = id
        self.provider = provider
        self.name = name
        self.status = status
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
    }

    public var isActive: Bool {
        status == .queued || status == .running
    }
}

public enum PanEngineEvent: Sendable, Equatable {
    case tasksUpdated([PanTask])
    case progressUpdated(taskID: String, downloadedBytes: Int64, totalBytes: Int64, speedBytesPerSecond: Int64)
    case captchaRequired(provider: PanProvider, challengeID: String)
}

/// Go pan-engine JSON-RPC client protocol (PLAN.md §3 / §4 / §5.2).
public protocol PanEngine: Sendable {
    func start() async throws
    func stop() async
    func detect(text: String) async -> PanDetectResult?
    func listShare(url: String, code: String?) async throws -> [PanShareEntry]
    func listTasks() async throws -> [PanTask]
    func pauseAll() async throws
    func resumeAll() async throws
}

public actor FakePanEngine: PanEngine {
    private var running = false
    private var tasks: [PanTask]

    public init(initialTasks: [PanTask] = []) {
        self.tasks = initialTasks
    }

    public func start() async throws {
        running = true
    }

    public func stop() async {
        running = false
    }

    public func detect(text: String) async -> PanDetectResult? {
        let lower = text.lowercased()
        if lower.contains("pan.baidu.com") {
            return PanDetectResult(provider: .baidu, normalizedURL: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if lower.contains("pan.quark.cn") {
            return PanDetectResult(provider: .quark, normalizedURL: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if lower.hasPrefix("magnet:?") {
            return PanDetectResult(provider: .torrent, normalizedURL: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if lower.contains("t.me/") {
            return PanDetectResult(provider: .telegram, normalizedURL: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    public func listShare(url: String, code: String?) async throws -> [PanShareEntry] {
        [
            PanShareEntry(id: "sample-1", name: "示例文件.mp4", isDirectory: false, sizeBytes: 128_000_000)
        ]
    }

    public func listTasks() async throws -> [PanTask] {
        tasks
    }

    public func pauseAll() async throws {
        tasks = tasks.map {
            PanTask(id: $0.id, provider: $0.provider, name: $0.name, status: $0.isActive ? .paused : $0.status, downloadedBytes: $0.downloadedBytes, totalBytes: $0.totalBytes)
        }
    }

    public func resumeAll() async throws {
        tasks = tasks.map {
            PanTask(id: $0.id, provider: $0.provider, name: $0.name, status: $0.status == .paused ? .running : $0.status, downloadedBytes: $0.downloadedBytes, totalBytes: $0.totalBytes)
        }
    }

    public var isRunning: Bool {
        running
    }
}
