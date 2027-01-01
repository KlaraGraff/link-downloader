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
    public typealias FMP4Finalizer = @Sendable (_ fmp4URL: URL, _ outputURL: URL) async throws -> URL

    private let remuxHook: RemuxHook
    private let remuxPairHook: RemuxPairHook
    private let isFMP4Hook: IsFMP4Hook
    private let fmp4Finalizer: FMP4Finalizer?

    public init(fmp4Finalizer: FMP4Finalizer? = nil) {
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
                "Pan.xcframework 未链接到 PanKit；请在宿主目标通过 GomobileTSRemuxer(remux:isFragmentedMP4:fmp4Finalizer:) 注入"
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
        fmp4Finalizer: FMP4Finalizer? = nil
    ) {
        self.remuxHook = remux
        self.remuxPairHook = remuxPair
        self.isFMP4Hook = isFragmentedMP4
        self.fmp4Finalizer = fmp4Finalizer
    }

    public static let noPairHook: RemuxPairHook = { _, _, _ in
        throw PanEngineError.startupFailed("RemuxTSPair is not wired")
    }

    /// Remuxes an MPEG-TS file to MP4 on a background utility task without blocking the main thread.
    public func remuxTS(inputURL: URL, outputURL: URL) async throws -> URL {
        try await run(outputURL) { [remuxHook] in try remuxHook(inputURL.path, outputURL.path) }
    }

    /// Puts the pictures of one MPEG-TS file and the sound of another into one MP4.
    public func remuxTSPair(videoURL: URL, audioURL: URL, outputURL: URL) async throws -> URL {
        try await run(outputURL) { [remuxPairHook] in
            try remuxPairHook(videoURL.path, audioURL.path, outputURL.path)
        }
    }

    private func run(_ outputURL: URL, _ remux: @escaping @Sendable () throws -> Void) async throws -> URL {
        try Task.checkCancellation()

        let isFMP4Hook = self.isFMP4Hook

        let wroteFMP4: Bool = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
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

#if canImport(MediaKit)
extension GomobileTSRemuxer: TSRemuxer {}
#endif
