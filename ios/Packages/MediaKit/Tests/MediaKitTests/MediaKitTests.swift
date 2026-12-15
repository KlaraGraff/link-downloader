import XCTest
@testable import MediaKit

final class MediaKitTests: XCTestCase {
    func testFakeMediaCapsOmitsVP9AndRespectsAV1Flag() async throws {
        let capsWithoutAV1 = FakeMediaCaps(supportsAV1Hardware: false)
        XCTAssertEqual(capsWithoutAV1.container(for: .h264), "mp4")
        XCTAssertEqual(capsWithoutAV1.container(for: .h265), "mp4")
        XCTAssertNil(capsWithoutAV1.container(for: .av1))
        XCTAssertNil(capsWithoutAV1.container(for: .vp9))

        let capsWithAV1 = FakeMediaCaps(supportsAV1Hardware: true)
        XCTAssertEqual(capsWithAV1.container(for: .av1), "mp4")
        XCTAssertTrue(capsWithAV1.isHardwareDecodeSupported(for: .av1))
        XCTAssertFalse(capsWithAV1.isHardwareDecodeSupported(for: .vp9))

        let muxer = FakeMuxer()
        let out = URL(fileURLWithPath: "/tmp/merged.mp4")
        let result = try await muxer.merge(
            MuxRequest(
                videoURL: URL(fileURLWithPath: "/tmp/v.mp4"),
                audioURL: URL(fileURLWithPath: "/tmp/a.m4a"),
                outputURL: out
            ),
            onProgress: { _ in }
        )
        XCTAssertEqual(result, out)
    }
}
