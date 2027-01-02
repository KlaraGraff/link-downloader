import Foundation
#if canImport(Pan)
import Pan
#endif
#if canImport(MediaKit)
import MediaKit
#endif

/// MPEG-TS → MP4 remuxer backed by Go `mediacommon` (`remux.RemuxTS`) inside `Pan.xcframework`.
///
/// Matches `MediaKit.TSRemuxer` (`func remuxTS(inputURL:outputURL:) async throws -> URL`).
/// When `Pan` emits a fragmented MP4 (e.g. >4 GB input exceeding 32-bit `stco` offsets) and an
/// optional `fmp4Finalizer` (such as `Muxer.remuxFragmentedMP4`) is injected, this remuxer
/// transparently converts the intermediate fMP4 into a standard MP4.
public struct GomobileTSRemuxer: Sendable {
    public typealias RemuxHook = @Sendable (_ inputPath: String, _ outputPath: String) throws -> Void
    public typealias RemuxPairHook = @Sendable (_ videoPath: String, _ audioPath: String, _ outputPath: String) throws -> Void
    public typealias IsFMP4Hook = @Sendable (_ path: String) -> Bool
    /// Free bytes for a folder, or nil when unknown.
    public typealias FreeSpace = @Sendable (_ directory: URL) -> Int64?
    public typealias FMP4Finalizer = @Sendable (_ fmp4URL: URL, _ outputURL: URL) async throws -> URL

    private let remuxHook: RemuxHook
    private let remuxPairHook: RemuxPairHook
    private let isFMP4Hook: IsFMP4Hook
    private let freeSpace: FreeSpace
    private let fmp4Finalizer: FMP4Finalizer?

    public init(freeSpace: @escaping FreeSpace, fmp4Finalizer: FMP4Finalizer? = nil) {
        self.freeSpace = freeSpace
        self.fmp4Finalizer = fmp4Finalizer
        #if canImport(Pan)
        self.remuxHook = { inputPath, outputPath in
            var err: NSError?
            let ok = RemuxRemuxTS(inputPath, outputPath, &err)
            if !ok {
                throw PanEngineError.transportError(err?.localizedDescription ?? "RemuxTS failed")
            }
        }
        self.remuxPairHook = { videoPath, audioPath, outputPath in
            var err: NSError?
            let ok = RemuxRemuxTSPair(videoPath, audioPath, outputPath, &err)
            if !ok {
                throw PanEngineError.transportError(err?.localizedDescription ?? "RemuxTSPair failed")
            }
        }
        self.isFMP4Hook = { path in
            RemuxIsFragmentedMP4(path)
        }
        #else
        self.remuxHook = { _, _ in
            throw PanEngineError.startupFailed(
                "Pan.xcframework 未链接到 PanKit；请在宿主目标通过 GomobileTSRemuxer(remux:isFragmentedMP4:freeSpace:fmp4Finalizer:) 注入"
            )
        }
        self.remuxPairHook = Self.noPairHook
        self.isFMP4Hook = { _ in false }
        #endif
    }

    public init(
        remux: @escaping RemuxHook,
        remuxPair: @escaping RemuxPairHook = Self.noPairHook,
        isFragmentedMP4: @escaping IsFMP4Hook = { _ in false },
        freeSpace: @escaping FreeSpace,
        fmp4Finalizer: FMP4Finalizer? = nil
    ) {
        self.remuxHook = remux
        self.remuxPairHook = remuxPair
        self.isFMP4Hook = isFragmentedMP4
        self.freeSpace = freeSpace
        self.fmp4Finalizer = fmp4Finalizer
    }

    public static let noPairHook: RemuxPairHook = { _, _, _ in
        throw PanEngineError.startupFailed("RemuxTSPair is not wired")
    }

    /// Remuxes an MPEG-TS file to MP4 on a background utility task without blocking the main thread.
    public func remuxTS(inputURL: URL, outputURL: URL) async throws -> URL {
        try await run([inputURL], outputURL) { [remuxHook] in try remuxHook(inputURL.path, outputURL.path) }
    }

    /// Puts the pictures of one MPEG-TS file and the sound of another into one MP4.
    public func remuxTSPair(videoURL: URL, audioURL: URL, outputURL: URL) async throws -> URL {
        try await run([videoURL, audioURL], outputURL) { [remuxPairHook] in
            try remuxPairHook(videoURL.path, audioURL.path, outputURL.path)
        }
    }

    /// A conversion writes the sound and pictures twice, first to a temporary file and then to the MP4,
    /// while the source stays. The last tenth is for the MP4 tables.
    static func requiredBytes(for inputs: [URL]) -> Int64 {
        let size = inputs.reduce(Int64(0)) { sum, url in
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            return sum + ((attributes?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        return size * 2 + size / 10
    }

    /// When the app is ended during a conversion, its temporary files stay and take the space that the retry
    /// needs. Each download has its own folder and converts one file at a time.
    private static func removeLeftovers(in directory: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix(".remux-payload-") || name.hasPrefix(".remux-out-")
            || (name.hasPrefix(".") && name.hasSuffix("-fmp4.mp4")) {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func run(
        _ inputs: [URL], _ outputURL: URL, _ remux: @escaping @Sendable () throws -> Void
    ) async throws -> URL {
        try Task.checkCancellation()

        let isFMP4Hook = self.isFMP4Hook
        let freeSpace = self.freeSpace

        let wroteFMP4: Bool = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let directory = outputURL.deletingLastPathComponent()
                    Self.removeLeftovers(in: directory)
                    let required = Self.requiredBytes(for: inputs)
                    if let available = freeSpace(directory), available < required {
                        throw TSRemuxSpaceError(requiredBytes: required, availableBytes: available)
                    }
                    try remux()
                    let isFrag = isFMP4Hook(outputURL.path)
                    continuation.resume(returning: isFrag)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        try Task.checkCancellation()

        if wroteFMP4, let finalizer = fmp4Finalizer {
            let tempFMP4 = outputURL
                .deletingLastPathComponent()
                .appendingPathComponent(".\(UUID().uuidString)-fmp4.mp4")
            let fm = FileManager.default
            try? fm.removeItem(at: tempFMP4)
            try fm.moveItem(at: outputURL, to: tempFMP4)
            defer { try? fm.removeItem(at: tempFMP4) }
            return try await finalizer(tempFMP4, outputURL)
        }

        return outputURL
    }
}

/// Thrown before anything is written. The source files are untouched.
struct TSRemuxSpaceError: Error, LocalizedError, Equatable {
    let requiredBytes: Int64
    let availableBytes: Int64

    var errorDescription: String? {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let required = formatter.string(fromByteCount: requiredBytes)
        let available = formatter.string(fromByteCount: max(0, availableBytes))
        return "存储空间不足，转换视频至少需要 \(required)（当前可用 \(available)）。请清理空间后重试"
    }
}

#if canImport(MediaKit)
extension GomobileTSRemuxer: TSRemuxer {}
#endif
