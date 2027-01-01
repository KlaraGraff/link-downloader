import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import MediaKit

final class ImageIOGifMakerTests: XCTestCase {
    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediakit-gif-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDir {
            try? FileManager.default.removeItem(at: workDir)
        }
    }

    func testMakeGIFCompressesWithinTightMaxBytesBudget() async throws {
        let videoURL = workDir.appendingPathComponent("anim.mp4")
        let gifURL = workDir.appendingPathComponent("out_compressed.gif")

        // Generate a colorful 480x270 24fps animated video whose raw GIF would easily exceed 250 KB.
        try await SyntheticMediaFactory.makeVideoMP4(
            at: videoURL,
            codec: .h264,
            width: 480,
            height: 270,
            fps: 24,
            durationSeconds: 1.5
        )

        let maxBytes = 150_000
        let maker = ImageIOGifMaker()
        let maxProgress = OSAllocatedUnfairLock(initialState: 0.0)
        let result = try await maker.makeGIFDetailed(
            GifRequest(sourceVideoURL: videoURL, outputGIFURL: gifURL, maxBytes: maxBytes),
            onProgress: { p in
                maxProgress.withLock { $0 = max($0, p) }
            }
        )

        XCTAssertEqual(result.outputURL, gifURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: gifURL.path))
        XCTAssertGreaterThan(result.fileSizeBytes, 0)
        XCTAssertLessThanOrEqual(result.fileSizeBytes, Int64(maxBytes), "GIF size \(result.fileSizeBytes) exceeded budget \(maxBytes)")
        XCTAssertEqual(maxProgress.withLock { $0 }, 1.0, accuracy: 0.001)

        // Verify valid GIF header (GIF87a or GIF89a) and multiple animated frames via ImageIO.
        let header = String(data: try Data(contentsOf: gifURL).prefix(6), encoding: .ascii)
        XCTAssertTrue(header == "GIF89a" || header == "GIF87a", "Unexpected GIF header: \(String(describing: header))")

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.gif.identifier)
        XCTAssertGreaterThanOrEqual(CGImageSourceGetCount(source), 10)
    }

    func testMakeGIFWithDefaultOneMBBudget() async throws {
        let videoURL = workDir.appendingPathComponent("clip.mp4")
        let gifURL = workDir.appendingPathComponent("out_1mb.gif")

        try await SyntheticMediaFactory.makeVideoMP4(
            at: videoURL,
            codec: .h264,
            width: 320,
            height: 180,
            fps: 20,
            durationSeconds: 1.0
        )

        let maker = ImageIOGifMaker()
        let producedURL = try await maker.makeGIF(GifRequest(sourceVideoURL: videoURL, outputGIFURL: gifURL))
        XCTAssertEqual(producedURL, gifURL)

        let attrs = try FileManager.default.attributesOfItem(atPath: gifURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(size, 0)
        XCTAssertLessThanOrEqual(size, 1_048_576)
    }

    /// 0 is the option 「原尺寸」: no limit, every frame at full size.
    func testMakeGIFWithoutALimitKeepsSizeAndFrameRate() async throws {
        let videoURL = workDir.appendingPathComponent("full.mp4")
        let gifURL = workDir.appendingPathComponent("out_full.gif")
        try await SyntheticMediaFactory.makeVideoMP4(
            at: videoURL, codec: .h264, width: 480, height: 270, fps: 20, durationSeconds: 1.5
        )

        let result = try await ImageIOGifMaker().makeGIFDetailed(
            GifRequest(sourceVideoURL: videoURL, outputGIFURL: gifURL, maxBytes: 0), onProgress: { _ in }
        )

        XCTAssertEqual(result.note, "")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.gif.identifier)
        XCTAssertEqual(Double(CGImageSourceGetCount(source)), 30, accuracy: 1)
        for index in [0, CGImageSourceGetCount(source) - 1] {
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, index, nil))
            XCTAssertEqual(frame.width, 480)
            XCTAssertEqual(frame.height, 270)
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            XCTAssertEqual(gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0, 0.05, accuracy: 0.011)
        }
    }

    func testGifPlanShrinksColorsThenFPSThenScale() {
        let start = ImageIOGifMaker.GifPlan(colors: 256, fps: 25, scale: 1.0)

        // Slight overshoot: reduces colors 256 -> 128 first, keeps fps & scale unchanged.
        let step1 = start.shrunk(over: 1.2)
        XCTAssertEqual(step1.colors, 128)
        XCTAssertEqual(step1.fps, 25, accuracy: 0.001)
        XCTAssertEqual(step1.scale, 1.0, accuracy: 0.001)

        // Moderate overshoot: reduces colors and fps, keeps scale intact until fps hits 10.
        let step2 = start.shrunk(over: 2.0)
        XCTAssertEqual(step2.colors, 128)
        XCTAssertLessThan(step2.fps, 25)
        XCTAssertGreaterThanOrEqual(step2.fps, 10)

        // Large overshoot: drops to min fps (10) and scales down dimensions.
        let step3 = start.shrunk(over: 8.0)
        XCTAssertEqual(step3.colors, 128)
        XCTAssertEqual(step3.fps, 10, accuracy: 0.001)
        XCTAssertLessThan(step3.scale, 1.0)
    }
}
