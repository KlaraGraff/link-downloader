import Foundation

// MARK: - Media Types & Errors (PLAN.md §5.4 / §15.6)

public enum VideoCodec: String, Sendable, Equatable, CaseIterable, Codable {
    case h264
    case h265
    case av1
    case vp9
}

public enum MediaKitError: Error, Sendable, Equatable, LocalizedError {
    case unreadableInput(String)
    case missingTrack(String)
    case unsupportedFormat(String)
    case writerFailed(String)
    case remuxFailed(String)
    case livePhotoFailed(String)
    case cancelled
    /// iOS took the video encoder away, usually because the app left the screen.
    case interrupted

    public var errorDescription: String? {
        switch self {
        case .unreadableInput(let msg): return "无法打开媒体文件：\(msg)"
        case .missingTrack(let track): return "媒体文件缺少 \(track) 轨道"
        case .unsupportedFormat(let msg): return "当前系统不支持该媒体格式：\(msg)"
        case .writerFailed(let msg): return "写入媒体文件失败：\(msg)"
        case .remuxFailed(let msg): return "转封装失败：\(msg)"
        case .livePhotoFailed(let msg): return "实况照片写入失败：\(msg)"
        case .cancelled: return "已取消"
        case .interrupted: return "系统中断了视频处理，请重试"
        }
    }
}

/// Media metadata inspected via AVFoundation for History "详细信息" and playability fallback checks.
public struct MediaFileInfo: Sendable, Equatable, Codable {
    public let width: Int
    public let height: Int
    public let frameRate: Double
    public let durationSeconds: Double
    public let videoCodecFourCC: String
    public let audioCodecFourCC: String
    public let bitrateBitsPerSecond: Int64
    public let isHDR: Bool
    public let hasDolbyVisionDVCC: Bool
    public let isPlayable: Bool
    public let fileSizeBytes: Int64

    public init(
        width: Int = 0,
        height: Int = 0,
        frameRate: Double = 0,
        durationSeconds: Double = 0,
        videoCodecFourCC: String = "",
        audioCodecFourCC: String = "",
        bitrateBitsPerSecond: Int64 = 0,
        isHDR: Bool = false,
        hasDolbyVisionDVCC: Bool = false,
        isPlayable: Bool = true,
        fileSizeBytes: Int64 = 0
    ) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.durationSeconds = durationSeconds
        self.videoCodecFourCC = videoCodecFourCC
        self.audioCodecFourCC = audioCodecFourCC
        self.bitrateBitsPerSecond = bitrateBitsPerSecond
        self.isHDR = isHDR
        self.hasDolbyVisionDVCC = hasDolbyVisionDVCC
        self.isPlayable = isPlayable
        self.fileSizeBytes = fileSizeBytes
    }
}

public struct MuxRequest: Sendable, Equatable {
    public let videoURL: URL
    public let audioURL: URL
    public let outputURL: URL
    public let preserveDolbyVision: Bool

    public init(videoURL: URL, audioURL: URL, outputURL: URL, preserveDolbyVision: Bool = true) {
        self.videoURL = videoURL
        self.audioURL = audioURL
        self.outputURL = outputURL
        self.preserveDolbyVision = preserveDolbyVision
    }
}

public struct GifRequest: Sendable, Equatable {
    public let sourceVideoURL: URL
    public let outputGIFURL: URL
    public let maxBytes: Int

    public init(sourceVideoURL: URL, outputGIFURL: URL, maxBytes: Int = 1_048_576) {
        self.sourceVideoURL = sourceVideoURL
        self.outputGIFURL = outputGIFURL
        self.maxBytes = maxBytes
    }
}

public struct GifResult: Sendable, Equatable {
    public let outputURL: URL
    public let fileSizeBytes: Int64
    public let note: String

    public init(outputURL: URL, fileSizeBytes: Int64 = 0, note: String = "") {
        self.outputURL = outputURL
        self.fileSizeBytes = fileSizeBytes
        self.note = note
    }
}

public struct LivePhotoPair: Sendable, Equatable {
    public let photoURL: URL
    public let pairedVideoURL: URL
    public let assetIdentifier: String

    public init(photoURL: URL, pairedVideoURL: URL, assetIdentifier: String = UUID().uuidString) {
        self.photoURL = photoURL
        self.pairedVideoURL = pairedVideoURL
        self.assetIdentifier = assetIdentifier
    }
}

public struct ClipRange: Sendable, Equatable, Codable {
    public let startSeconds: Double
    public let endSeconds: Double

    public init(startSeconds: Double, endSeconds: Double) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }

    public var durationSeconds: Double { max(0, endSeconds - startSeconds) }
}

/// Byte-range reader seam backed by Python `clip_read` / `clip_close` for on-demand remote clipping.
public protocol ClipByteSource: Sendable {
    var totalBytes: Int64 { get }
    var contentTypeUTI: String { get }
    func readRange(start: Int64, end: Int64) async throws -> Data
    func close() async
}

public struct RemoteClipRequest: Sendable {
    public let videoSource: any ClipByteSource
    public let audioSource: (any ClipByteSource)?
    public let range: ClipRange
    public let outputURL: URL

    public init(
        videoSource: any ClipByteSource,
        audioSource: (any ClipByteSource)? = nil,
        range: ClipRange,
        outputURL: URL
    ) {
        self.videoSource = videoSource
        self.audioSource = audioSource
        self.range = range
        self.outputURL = outputURL
    }
}

public struct DanmakuRenderOptions: Sendable, Equatable, Codable {
    public let targetFPS: Int
    public let allowHEVCFallback: Bool
    public let preferFPSOverResolution: Bool
    public let displayAreaPercent: Int

    public init(
        targetFPS: Int = 60,
        allowHEVCFallback: Bool = false,
        preferFPSOverResolution: Bool = false,
        displayAreaPercent: Int = 75
    ) {
        self.targetFPS = targetFPS
        self.allowHEVCFallback = allowHEVCFallback
        self.preferFPSOverResolution = preferFPSOverResolution
        self.displayAreaPercent = displayAreaPercent
    }
}

public struct DanmakuRenderResult: Sendable, Equatable {
    public let outputURL: URL
    public let note: String
    public let diagnostics: String

    public init(outputURL: URL, note: String = "", diagnostics: String = "") {
        self.outputURL = outputURL
        self.note = note
        self.diagnostics = diagnostics
    }
}

// MARK: - MediaKit Service Protocols (PLAN.md §4 / §5.4 / §15.6)

/// AVFoundation passthrough muxer (PLAN.md §4 / §5.4 / §15.6).
/// Implementations MUST feed video & audio tracks concurrently on independent queues with `outputSettings: nil`.
public protocol Muxer: Sendable {
    func merge(_ request: MuxRequest, onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL
    func remuxFragmentedMP4(
        inputURL: URL,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL
    func inspectMedia(at url: URL) async throws -> MediaFileInfo
    func isMPEGTS(at url: URL) -> Bool
}

/// MPEG-TS → MP4 remuxer backed by Go `mediacommon` inside `Pan.xcframework` (PLAN.md §5.2 / §5.4 / M5).
public protocol TSRemuxer: Sendable {
    func remuxTS(inputURL: URL, outputURL: URL) async throws -> URL
    /// Pictures and sound of an HLS stream in two MPEG-TS files → one MP4, in step.
    func remuxTSPair(videoURL: URL, audioURL: URL, outputURL: URL) async throws -> URL
}

public extension TSRemuxer {
    func remuxTSPair(videoURL: URL, audioURL: URL, outputURL: URL) async throws -> URL {
        throw MediaKitError.remuxFailed("无法合并两个 MPEG-TS 文件")
    }
}

/// VideoToolbox hardware decode capability check (PLAN.md §4 / §5.1 / §5.4 / §15.6).
public protocol MediaCaps: Sendable {
    func container(for codec: VideoCodec, width: Int, height: Int, fps: Double, isHDR: Bool) -> String?
    func isHardwareDecodeSupported(for codec: VideoCodec) -> Bool
}

public extension MediaCaps {
    /// Convenience 1-arg overload preserved for M0 tests and callers.
    func container(for codec: VideoCodec) -> String? {
        container(for: codec, width: 1920, height: 1080, fps: 30, isHDR: false)
    }
}

/// ImageIO animated GIF maker (PLAN.md §4 / §5.4 / §15.6).
public protocol GifMaker: Sendable {
    func makeGIF(_ request: GifRequest) async throws -> URL
    func makeGIFDetailed(
        _ request: GifRequest,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> GifResult
}

public extension GifMaker {
    func makeGIFDetailed(
        _ request: GifRequest,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> GifResult {
        let url = try await makeGIF(request)
        onProgress(1.0)
        return GifResult(outputURL: url)
    }
}

/// iOS Live Photo writer replacing Android Motion Photo (PLAN.md §4 / §5.4 / §15.6).
public protocol LivePhotoWriter: Sendable {
    func saveLivePhoto(_ pair: LivePhotoPair) async throws -> String
}

/// Partial range media reader supporting both local fragmented files and on-demand `AVAssetResourceLoader` streams.
public protocol ClipReader: Sendable {
    func exportClip(from sourceURL: URL, range: ClipRange, outputURL: URL) async throws -> URL
    func exportRemoteClip(
        _ request: RemoteClipRequest,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL
}

/// Foreground danmaku video composer (PLAN.md §4 / §5.4 / M12).
public protocol DanmakuComposer: Sendable {
    func render(videoURL: URL, danmakuXMLURL: URL, outputURL: URL) async throws -> URL
    func renderWithLayout(
        videoURL: URL,
        danmakuLayoutJSONURL: URL,
        outputURL: URL,
        options: DanmakuRenderOptions,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> DanmakuRenderResult
}

public extension DanmakuComposer {
    func renderWithLayout(
        videoURL: URL,
        danmakuLayoutJSONURL: URL,
        outputURL: URL,
        options: DanmakuRenderOptions,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> DanmakuRenderResult {
        let url = try await render(videoURL: videoURL, danmakuXMLURL: danmakuLayoutJSONURL, outputURL: outputURL)
        onProgress(1.0)
        return DanmakuRenderResult(outputURL: url)
    }
}

public struct MediaServices: Sendable {
    public let muxer: any Muxer
    public let tsRemuxer: any TSRemuxer
    public let mediaCaps: any MediaCaps
    public let gifMaker: any GifMaker
    public let livePhotoWriter: any LivePhotoWriter
    public let clipReader: any ClipReader
    public let danmakuComposer: any DanmakuComposer

    public init(
        muxer: any Muxer,
        tsRemuxer: any TSRemuxer = FakeTSRemuxer(),
        mediaCaps: any MediaCaps,
        gifMaker: any GifMaker,
        livePhotoWriter: any LivePhotoWriter,
        clipReader: any ClipReader,
        danmakuComposer: any DanmakuComposer
    ) {
        self.muxer = muxer
        self.tsRemuxer = tsRemuxer
        self.mediaCaps = mediaCaps
        self.gifMaker = gifMaker
        self.livePhotoWriter = livePhotoWriter
        self.clipReader = clipReader
        self.danmakuComposer = danmakuComposer
    }
}

// MARK: - Preview / Stub Implementations

public struct FakeMuxer: Muxer {
    public init() {}

    public func merge(_ request: MuxRequest, onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        onProgress(1.0)
        return request.outputURL
    }

    public func remuxFragmentedMP4(
        inputURL: URL,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        onProgress(1.0)
        return outputURL
    }

    public func inspectMedia(at url: URL) async throws -> MediaFileInfo {
        MediaFileInfo(
            width: 1920,
            height: 1080,
            frameRate: 30,
            durationSeconds: 185,
            videoCodecFourCC: "avc1",
            audioCodecFourCC: "mp4a",
            bitrateBitsPerSecond: 4_200_000,
            isHDR: false,
            hasDolbyVisionDVCC: false,
            isPlayable: true,
            fileSizeBytes: 0
        )
    }

    public func isMPEGTS(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return url.pathExtension.lowercased() == "ts"
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 564), data.count >= 377 else {
            return url.pathExtension.lowercased() == "ts"
        }
        return data[0] == 0x47 && data[188] == 0x47 && data[376] == 0x47
    }
}

public struct FakeTSRemuxer: TSRemuxer {
    public init() {}

    public func remuxTS(inputURL: URL, outputURL: URL) async throws -> URL {
        outputURL
    }
}

public struct FakeMediaCaps: MediaCaps {
    public let supportsAV1Hardware: Bool

    public init(supportsAV1Hardware: Bool = false) {
        self.supportsAV1Hardware = supportsAV1Hardware
    }

    public func container(for codec: VideoCodec, width: Int, height: Int, fps: Double, isHDR: Bool) -> String? {
        switch codec {
        case .h264, .h265:
            return "mp4"
        case .av1:
            return supportsAV1Hardware ? "mp4" : nil
        case .vp9:
            // PLAN.md §5.4: AVFoundation cannot open WebM; VP9 is intentionally omitted on iOS.
            return nil
        }
    }

    public func isHardwareDecodeSupported(for codec: VideoCodec) -> Bool {
        switch codec {
        case .h264, .h265:
            return true
        case .av1:
            return supportsAV1Hardware
        case .vp9:
            return false
        }
    }
}

public struct FakeGifMaker: GifMaker {
    public init() {}

    public func makeGIF(_ request: GifRequest) async throws -> URL {
        request.outputGIFURL
    }
}

public struct FakeLivePhotoWriter: LivePhotoWriter {
    public init() {}

    public func saveLivePhoto(_ pair: LivePhotoPair) async throws -> String {
        "photos://preview-livephoto"
    }
}

public struct FakeClipByteSource: ClipByteSource {
    public let data: Data
    public let contentTypeUTI: String

    public var totalBytes: Int64 { Int64(data.count) }

    public init(data: Data, contentTypeUTI: String = "public.mpeg-4") {
        self.data = data
        self.contentTypeUTI = contentTypeUTI
    }

    public func readRange(start: Int64, end: Int64) async throws -> Data {
        let lower = max(0, min(Int(start), data.count))
        let upper = max(lower, min(Int(end), data.count))
        return data.subdata(in: lower..<upper)
    }

    public func close() async {}
}

public struct FakeClipReader: ClipReader {
    public init() {}

    public func exportClip(from sourceURL: URL, range: ClipRange, outputURL: URL) async throws -> URL {
        outputURL
    }

    public func exportRemoteClip(
        _ request: RemoteClipRequest,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        onProgress(1.0)
        return request.outputURL
    }
}

public struct FakeDanmakuComposer: DanmakuComposer {
    public init() {}

    public func render(videoURL: URL, danmakuXMLURL: URL, outputURL: URL) async throws -> URL {
        outputURL
    }
}

public extension MediaServices {
    static var preview: MediaServices {
        MediaServices(
            muxer: FakeMuxer(),
            tsRemuxer: FakeTSRemuxer(),
            mediaCaps: FakeMediaCaps(),
            gifMaker: FakeGifMaker(),
            livePhotoWriter: FakeLivePhotoWriter(),
            clipReader: FakeClipReader(),
            danmakuComposer: FakeDanmakuComposer()
        )
    }
}
