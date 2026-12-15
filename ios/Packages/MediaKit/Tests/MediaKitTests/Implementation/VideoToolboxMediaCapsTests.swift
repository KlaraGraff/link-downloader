import CoreMedia
import XCTest
@testable import MediaKit

final class VideoToolboxMediaCapsTests: XCTestCase {
    func testRealVideoToolboxCapsOmitsVP9AndExposesMP4ForH264AndH265() {
        let caps = VideoToolboxMediaCaps()

        XCTAssertEqual(caps.container(for: .h264), "mp4")
        XCTAssertEqual(caps.container(for: .h265), "mp4")
        XCTAssertEqual(caps.container(for: .h265, width: 3840, height: 2160, fps: 60, isHDR: true), "mp4")

        // VP9 is unconditionally omitted on iOS.
        XCTAssertNil(caps.container(for: .vp9))
        XCTAssertNil(caps.container(for: .vp9, width: 1920, height: 1080, fps: 30, isHDR: false))
        XCTAssertFalse(caps.isHardwareDecodeSupported(for: .vp9))

        // AV1 container tracks hardware decode availability consistently.
        let av1HW = caps.isHardwareDecodeSupported(for: .av1)
        XCTAssertEqual(caps.container(for: .av1), av1HW ? "mp4" : nil)
    }

    func testInjectedHardwareProbeControlsAV1AndAlwaysRejectsVP9() {
        let capsWithAV1 = VideoToolboxMediaCaps { codecType in
            codecType == kCMVideoCodecType_H264
                || codecType == kCMVideoCodecType_HEVC
                || codecType == kCMVideoCodecType_AV1
        }
        XCTAssertTrue(capsWithAV1.isHardwareDecodeSupported(for: .h264))
        XCTAssertTrue(capsWithAV1.isHardwareDecodeSupported(for: .h265))
        XCTAssertTrue(capsWithAV1.isHardwareDecodeSupported(for: .av1))
        XCTAssertFalse(capsWithAV1.isHardwareDecodeSupported(for: .vp9))
        XCTAssertEqual(capsWithAV1.container(for: .av1, width: 3840, height: 2160, fps: 60, isHDR: true), "mp4")
        XCTAssertNil(capsWithAV1.container(for: .vp9, width: 1920, height: 1080, fps: 30, isHDR: false))

        let capsWithoutAV1 = VideoToolboxMediaCaps { codecType in
            codecType == kCMVideoCodecType_H264 || codecType == kCMVideoCodecType_HEVC
        }
        XCTAssertFalse(capsWithoutAV1.isHardwareDecodeSupported(for: .av1))
        XCTAssertNil(capsWithoutAV1.container(for: .av1, width: 3840, height: 2160, fps: 60, isHDR: false))
        XCTAssertEqual(capsWithoutAV1.container(for: .h264), "mp4")
        XCTAssertEqual(capsWithoutAV1.container(for: .h265), "mp4")
    }
}
