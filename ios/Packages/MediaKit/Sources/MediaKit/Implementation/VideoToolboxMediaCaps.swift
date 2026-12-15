import CoreMedia
import Foundation
import VideoToolbox

/// VideoToolbox-backed hardware decode capability reporter for iOS/macOS.
///
/// - H.264 / H.265 are always playable and muxable into MP4 on iOS 17+.
/// - AV1 is exposed as MP4 only when `VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)` returns `true`
///   (A17 Pro+ / M3+).
/// - VP9 / WebM is intentionally unsupported on iOS (`nil` / `false`) because AVFoundation cannot open WebM.
public struct VideoToolboxMediaCaps: MediaCaps, Sendable {
    private let hardwareDecodeProbe: @Sendable (CMVideoCodecType) -> Bool

    public init() {
        self.init(hardwareDecodeProbe: { codecType in
            VTIsHardwareDecodeSupported(codecType)
        })
    }

    /// Testable initializer allowing deterministic hardware-capability injection.
    public init(hardwareDecodeProbe: @escaping @Sendable (CMVideoCodecType) -> Bool) {
        self.hardwareDecodeProbe = hardwareDecodeProbe
    }

    public func container(
        for codec: VideoCodec,
        width: Int,
        height: Int,
        fps: Double,
        isHDR: Bool
    ) -> String? {
        switch codec {
        case .h264:
            return "mp4"
        case .h265:
            return "mp4"
        case .av1:
            return isHardwareDecodeSupported(for: .av1) ? "mp4" : nil
        case .vp9:
            return nil
        }
    }

    public func isHardwareDecodeSupported(for codec: VideoCodec) -> Bool {
        switch codec {
        case .h264:
            return hardwareDecodeProbe(kCMVideoCodecType_H264)
        case .h265:
            return hardwareDecodeProbe(kCMVideoCodecType_HEVC)
        case .av1:
            return hardwareDecodeProbe(kCMVideoCodecType_AV1)
        case .vp9:
            return false
        }
    }
}
