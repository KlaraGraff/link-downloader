import Dispatch
import Foundation

// MARK: - Macro-Chunk Slicer

/// Stateless byte-range slicer for Tier 2 background `URLSession` transfers.
///
/// - Preserves whole-file sentinel ranges (`endOffset < 0`, used by PR 4 for unprobed streams) verbatim.
/// - Uses 64 MB macro-chunks when `maxChunkBytes <= 0`; the handoff passes `partBytes` for streams without a cap.
/// - Honors positive `maxChunkBytes` directly (e.g. YouTube 10 MB) without clamping down to 8 MB.
public enum BackgroundChunkSlicer {
    public static let defaultMacroChunkBytes: Int64 = 64 * 1024 * 1024

    /// Small, because a stopped part is lost, but few enough that the system can get all of them at once.
    static func partBytes(forRemaining bytes: Int64) -> Int64 {
        min(max(bytes / 80 + 1, 16 * 1024 * 1024), defaultMacroChunkBytes)
    }

    public static func sliceRanges(
        _ ranges: [BackgroundChunkRange],
        maxChunkBytes: Int64 = defaultMacroChunkBytes
    ) -> [BackgroundChunkRange] {
        let limit = maxChunkBytes > 0 ? maxChunkBytes : defaultMacroChunkBytes
        var result: [BackgroundChunkRange] = []
        result.reserveCapacity(ranges.count)

        for range in ranges {
            if range.endOffset < 0 {
                result.append(range)
                continue
            }
            guard range.startOffset >= 0, range.endOffset > range.startOffset else {
                continue
            }
            var cursor = range.startOffset
            while cursor < range.endOffset {
                let remaining = range.endOffset - cursor
                let step = min(limit, remaining)
                let end = cursor + step
                result.append(BackgroundChunkRange(
                    streamIndex: range.streamIndex,
                    startOffset: cursor,
                    endOffset: end
                ))
                cursor = end
            }
        }
        return result
    }
}

// MARK: - Crash-Safe Handoff Plan Persistence

/// Per-stream metadata persisted alongside `bg_chunks` so cold background wakes can pump pending slices.
public struct BackgroundHandoffStreamMeta: Codable, Equatable, Sendable {
    public let streamIndex: Int
    public let urlCandidates: [String]
    public let headers: [String: String]
    public let partFilePath: String
    public let stateFilePath: String
    public let totalBytes: Int64
    public let approximateSize: Bool?
    public let preHandoffDownloadedBytes: Int64

    public init(
        streamIndex: Int,
        urlCandidates: [String],
        headers: [String: String] = [:],
        partFilePath: String,
        stateFilePath: String,
        totalBytes: Int64,
        approximateSize: Bool? = nil,
        preHandoffDownloadedBytes: Int64 = 0
    ) {
        self.streamIndex = streamIndex
        self.urlCandidates = urlCandidates
        self.headers = headers
        self.partFilePath = partFilePath
        self.stateFilePath = stateFilePath
        self.totalBytes = totalBytes
        self.approximateSize = approximateSize
        self.preHandoffDownloadedBytes = preHandoffDownloadedBytes
    }
}

/// The download result Python would return for this selection, saved while it still knows the selection.
/// Lets the queue merge and save a finished background download after the app was closed.
public struct BackgroundFinishPlan: Codable, Equatable, Sendable {
    public struct File: Codable, Equatable, Sendable {
        /// Name inside the task's work folder. The folder itself can move with the app's container.
        public let name: String
        /// Exact size, or 0 when the site gave none.
        public let size: Int64
    }

    public let videoKey: String
    public let title: String
    public let tag: String
    public let index: Int
    public let audioOnly: Bool
    public let extractAudio: Bool
    public let gifMaxBytes: Int?
    public let files: [File]

    /// The finished files, only if this plan is for `record` and every file is complete.
    func verifiedFiles(for record: DownloadTaskRecord, in workDir: URL) -> [URL]? {
        guard !videoKey.isEmpty, videoKey == record.mediaKey, title == record.title, index == record.optionIndex,
              !files.isEmpty, Set(files.map(\.name)).count == files.count else { return nil }
        var urls: [URL] = []
        for file in files {
            guard StoragePaths.isFolderName(file.name) else { return nil }
            let url = workDir.appendingPathComponent(file.name, isDirectory: false)
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes?[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes?[.size] as? NSNumber)?.int64Value,
                  size > 0, file.size == 0 || size == file.size else { return nil }
            urls.append(url)
        }
        return urls
    }
}

/// Zero-migration sidecar plan stored at `work/<taskID>/bg/handoff_plan.json`.
public struct BackgroundHandoffPlan: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let taskID: String
    public let totalBytes: Int64
    public let preHandoffDownloadedBytes: Int64
    public let streams: [BackgroundHandoffStreamMeta]
    /// Missing in plans written by older versions.
    public let finish: BackgroundFinishPlan?

    public init(
        version: Int = BackgroundHandoffPlan.currentVersion,
        taskID: String,
        totalBytes: Int64,
        preHandoffDownloadedBytes: Int64 = 0,
        streams: [BackgroundHandoffStreamMeta],
        finish: BackgroundFinishPlan? = nil
    ) {
        self.version = version
        self.taskID = taskID
        self.totalBytes = totalBytes
        self.preHandoffDownloadedBytes = preHandoffDownloadedBytes
        self.streams = streams
        self.finish = finish
    }
}

/// Atomic file store for `work/<taskID>/bg/handoff_plan.json`.
///
/// Uses `.atomic` replacement, sets `isExcludedFromBackup = true` on work/bg directories and the plan file,
/// and applies `completeFileProtectionUntilFirstUserAuthentication` on iOS so locked-screen background
/// wakes can read the plan safely.
public enum BackgroundHandoffPlanStore {
    public static let planFileName = "handoff_plan.json"

    public static func planURL(paths: StoragePaths, taskID: String) -> URL {
        paths.backgroundChunksDirectory(forTaskID: taskID)
            .appendingPathComponent(planFileName, isDirectory: false)
    }

    public static func save(_ plan: BackgroundHandoffPlan, paths: StoragePaths) throws {
        let fm = FileManager.default
        let workDir = paths.workDirectory(forTaskID: plan.taskID)
        let bgDir = paths.backgroundChunksDirectory(forTaskID: plan.taskID)
        let fileURL = planURL(paths: paths, taskID: plan.taskID)

        try fm.createDirectory(at: bgDir, withIntermediateDirectories: true)
        excludeFromBackup(workDir)
        excludeFromBackup(bgDir)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(plan)

        #if os(iOS)
        let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let writeOptions: Data.WritingOptions = [.atomic]
        #endif
        try data.write(to: fileURL, options: writeOptions)
        excludeFromBackup(fileURL)
    }

    public static func load(taskID: String, paths: StoragePaths) -> BackgroundHandoffPlan? {
        let fileURL = planURL(paths: paths, taskID: taskID)
        guard let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        return try? JSONDecoder().decode(BackgroundHandoffPlan.self, from: data)
    }

    public static func remove(taskID: String, paths: StoragePaths) {
        let fileURL = planURL(paths: paths, taskID: taskID)
        try? FileManager.default.removeItem(at: fileURL)
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }
}

// MARK: - Streaming `.part` Chunk Writer

public enum BackgroundChunkWriterError: Error, LocalizedError, Equatable, Sendable {
    case invalidRange(startOffset: Int64, endOffset: Int64)
    case sourceFileMissing(path: String)
    case byteLengthMismatch(expected: Int64, actual: Int64)

    public var errorDescription: String? {
        switch self {
        case let .invalidRange(startOffset, endOffset):
            return "无效的分片字节区间: [\(startOffset), \(endOffset))"
        case let .sourceFileMissing(path):
            return "分片临时文件不存在: \(path)"
        case let .byteLengthMismatch(expected, actual):
            return "分片字节数不匹配: 预期 \(expected)，实际 \(actual)"
        }
    }
}

/// Dedicated serial `.utility`-QoS actor that streams downloaded `.bin` chunks into `.part` files
/// using a fixed-size buffer (default 256 KB) and removes each `.bin` only after `synchronize()` succeeds.
public actor BackgroundChunkStreamWriter {
    public static let defaultBufferSize: Int = 256 * 1024

    private let bufferSize: Int
    private let ioQueue: DispatchSerialQueue

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        ioQueue.asUnownedSerialExecutor()
    }

    public init(bufferSize: Int = 256 * 1024) {
        self.bufferSize = bufferSize > 0 ? bufferSize : Self.defaultBufferSize
        self.ioQueue = DispatchSerialQueue(
            label: "io.github.klaragraff.linkdownloader.bgchunkwriter",
            qos: .utility
        )
    }

    /// Streams `localFileURL` into `partFilePath` at `startOffset` in fixed-size chunks,
    /// calls `synchronize()`, verifies the copied byte count matches `endOffset - startOffset`,
    /// and deletes `localFileURL` only after durable flush succeeds.
    public func writeChunkAndDeleteTemp(
        localFileURL: URL,
        toPartPath partFilePath: String,
        startOffset: Int64,
        endOffset: Int64
    ) async throws {
        try performWriteChunkAndDeleteTemp(
            localFileURL: localFileURL,
            toPartPath: partFilePath,
            startOffset: startOffset,
            endOffset: endOffset
        )
    }

    /// Crash-recovery / reconciliation helper:
    /// - If `chunk.localFilePath != nil`: streams the `.bin` into `.part` and deletes `.bin` (returns `false` if `.bin` is missing).
    /// - If `chunk.localFilePath == nil` (already flushed pending `handoff_import`): verifies `.part` exists with length >= `endOffset`.
    public func ensureFlushedToPart(chunk: BackgroundChunkRecord) async throws -> Bool {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard chunk.startOffset >= 0, chunk.endOffset > chunk.startOffset else {
            return false
        }

        let fm = FileManager.default
        if let localPath = chunk.localFilePath {
            guard !localPath.isEmpty, fm.fileExists(atPath: localPath) else {
                return false
            }
            try performWriteChunkAndDeleteTemp(
                localFileURL: URL(fileURLWithPath: localPath),
                toPartPath: chunk.partFilePath,
                startOffset: chunk.startOffset,
                endOffset: chunk.endOffset
            )
            return true
        }

        guard fm.fileExists(atPath: chunk.partFilePath) else {
            return false
        }
        let attrs = try fm.attributesOfItem(atPath: chunk.partFilePath)
        let partSize = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        return partSize >= chunk.endOffset
    }

    private func performWriteChunkAndDeleteTemp(
        localFileURL: URL,
        toPartPath partFilePath: String,
        startOffset: Int64,
        endOffset: Int64
    ) throws {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard startOffset >= 0, endOffset > startOffset else {
            throw BackgroundChunkWriterError.invalidRange(startOffset: startOffset, endOffset: endOffset)
        }
        let expectedBytes = endOffset - startOffset

        let fm = FileManager.default
        guard fm.fileExists(atPath: localFileURL.path) else {
            throw BackgroundChunkWriterError.sourceFileMissing(path: localFileURL.path)
        }
        let sourceAttrs = try fm.attributesOfItem(atPath: localFileURL.path)
        let actualFileBytes = (sourceAttrs[.size] as? NSNumber)?.int64Value ?? -1
        guard actualFileBytes == expectedBytes else {
            throw BackgroundChunkWriterError.byteLengthMismatch(expected: expectedBytes, actual: actualFileBytes)
        }

        let partURL = URL(fileURLWithPath: partFilePath)
        let parentDir = partURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        Self.excludeFromBackup(parentDir)
        if !fm.fileExists(atPath: partFilePath) {
            fm.createFile(atPath: partFilePath, contents: nil)
        }
        Self.excludeFromBackup(partURL)

        do {
            let readHandle = try FileHandle(forReadingFrom: localFileURL)
            defer { try? readHandle.close() }

            let writeHandle = try FileHandle(forUpdating: partURL)
            defer { try? writeHandle.close() }

            try writeHandle.seek(toOffset: UInt64(startOffset))

            var totalCopied: Int64 = 0
            while true {
                let finished: Bool = try autoreleasepool {
                    guard let block = try readHandle.read(upToCount: bufferSize), !block.isEmpty else {
                        return true
                    }
                    try writeHandle.write(contentsOf: block)
                    totalCopied += Int64(block.count)
                    return false
                }
                if finished {
                    break
                }
            }

            guard totalCopied == expectedBytes else {
                throw BackgroundChunkWriterError.byteLengthMismatch(expected: expectedBytes, actual: totalCopied)
            }
            try writeHandle.synchronize()
        }

        // Delete temp `.bin` only after durable `synchronize()` succeeds and handles are closed.
        try fm.removeItem(at: localFileURL)
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }
}
