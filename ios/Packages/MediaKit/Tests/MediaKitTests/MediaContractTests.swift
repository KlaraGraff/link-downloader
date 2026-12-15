import XCTest
@testable import MediaKit

final class MediaContractTests: XCTestCase {
    func testMediaServicesPreviewStubsAndMPEGTSDetection() async throws {
        let services = MediaServices.preview

        // Verify MPEG-TS sync-byte detection (0x47 at offsets 0, 188, 376).
        let tempDir = FileManager.default.temporaryDirectory
        let tsURL = tempDir.appendingPathComponent("contract-test-\(UUID().uuidString).bin")
        var bytes = Data(repeating: 0, count: 564)
        bytes[0] = 0x47
        bytes[188] = 0x47
        bytes[376] = 0x47
        try bytes.write(to: tsURL)
        defer { try? FileManager.default.removeItem(at: tsURL) }

        XCTAssertTrue(services.muxer.isMPEGTS(at: tsURL))

        let outMP4 = tempDir.appendingPathComponent("remuxed.mp4")
        let remuxed = try await services.tsRemuxer.remuxTS(inputURL: tsURL, outputURL: outMP4)
        XCTAssertEqual(remuxed, outMP4)

        let info = try await services.muxer.inspectMedia(at: outMP4)
        XCTAssertTrue(info.isPlayable)

        let source = FakeClipByteSource(data: Data([0, 1, 2, 3, 4, 5]))
        let slice = try await source.readRange(start: 1, end: 4)
        XCTAssertEqual(slice, Data([1, 2, 3]))

        let clipOut = tempDir.appendingPathComponent("clip.mp4")
        let exported = try await services.clipReader.exportRemoteClip(
            RemoteClipRequest(videoSource: source, range: ClipRange(startSeconds: 5, endSeconds: 15), outputURL: clipOut),
            onProgress: { _ in }
        )
        XCTAssertEqual(exported, clipOut)
    }

    func testMediaCapsFullSignatureHonorsVP9AndAV1() {
        let caps = FakeMediaCaps(supportsAV1Hardware: true)
        XCTAssertEqual(caps.container(for: .av1, width: 3840, height: 2160, fps: 60, isHDR: true), "mp4")
        XCTAssertNil(caps.container(for: .vp9, width: 3840, height: 2160, fps: 60, isHDR: false))
    }
}
