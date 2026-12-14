import Foundation

public enum VideoCodec: String, Sendable, Equatable, CaseIterable {
    case h264
    case h265
    case av1
    case vp9
}

public struct MuxRequest: Sendable, Equatable {
    public let videoURL: URL
    public let audioURL: URL
    public let outputURL: URL

    public init(videoURL: URL, audioURL: URL, outputURL: URL) {
        self.videoURL = videoURL
        self.audioURL = audioURL
        self.outputURL = outputURL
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

public struct LivePhotoPair: Sendable, Equatable {
    public let photoURL: URL
    public let pairedVideoURL: URL

    public init(photoURL: URL, pairedVideoURL: URL) {
        self.photoURL = photoURL
        self.pairedVideoURL = pairedVideoURL
    }
}

public struct ClipRange: Sendable, Equatable {
    public let startSeconds: Double
    public let endSeconds: Double

    public init(startSeconds: Double, endSeconds: Double) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

/// AVFoundation passthrough muxer (PLAN.md §4 / §5.4).
public protocol Muxer: Sendable {
    func merge(_ request: MuxRequest, onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL
}

/// VideoToolbox hardware decode capability check (PLAN.md §4 / §5.1 / §5.4).
public protocol MediaCaps: Sendable {
    func container(for codec: VideoCodec) -> String?
    func isHardwareDecodeSupported(for codec: VideoCodec) -> Bool
}

/// ImageIO animated GIF maker (PLAN.md §4 / §5.4).
public protocol GifMaker: Sendable {
    func makeGIF(_ request: GifRequest) async throws -> URL
}

/// iOS Live Photo writer replacing Android Motion Photo (PLAN.md §4 / §5.4).
public protocol LivePhotoWriter: Sendable {
    func saveLivePhoto(_ pair: LivePhotoPair) async throws -> String
}

/// Partial range media reader (PLAN.md §4 / §5.4).
public protocol ClipReader: Sendable {
    func exportClip(from sourceURL: URL, range: ClipRange, outputURL: URL) async throws -> URL
}

/// Foreground danmaku video composer (PLAN.md §4 / §5.4).
public protocol DanmakuComposer: Sendable {
    func render(videoURL: URL, danmakuXMLURL: URL, outputURL: URL) async throws -> URL
}

public struct MediaServices: Sendable {
    public let muxer: any Muxer
    public let mediaCaps: any MediaCaps
    public let gifMaker: any GifMaker
    public let livePhotoWriter: any LivePhotoWriter
    public let clipReader: any ClipReader
    public let danmakuComposer: any DanmakuComposer

    public init(
        muxer: any Muxer,
        mediaCaps: any MediaCaps,
        gifMaker: any GifMaker,
        livePhotoWriter: any LivePhotoWriter,
        clipReader: any ClipReader,
        danmakuComposer: any DanmakuComposer
    ) {
        self.muxer = muxer
        self.mediaCaps = mediaCaps
        self.gifMaker = gifMaker
        self.livePhotoWriter = livePhotoWriter
        self.clipReader = clipReader
        self.danmakuComposer = danmakuComposer
    }
}

// MARK: - Preview / M0 Fake Implementations

public struct FakeMuxer: Muxer {
    public init() {}

    public func merge(_ request: MuxRequest, onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        onProgress(1.0)
        return request.outputURL
    }
}

public struct FakeMediaCaps: MediaCaps {
    public let supportsAV1Hardware: Bool

    public init(supportsAV1Hardware: Bool = false) {
        self.supportsAV1Hardware = supportsAV1Hardware
    }

    public func container(for codec: VideoCodec) -> String? {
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

public struct FakeClipReader: ClipReader {
    public init() {}

    public func exportClip(from sourceURL: URL, range: ClipRange, outputURL: URL) async throws -> URL {
        outputURL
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
            mediaCaps: FakeMediaCaps(),
            gifMaker: FakeGifMaker(),
            livePhotoWriter: FakeLivePhotoWriter(),
            clipReader: FakeClipReader(),
            danmakuComposer: FakeDanmakuComposer()
        )
    }
}
