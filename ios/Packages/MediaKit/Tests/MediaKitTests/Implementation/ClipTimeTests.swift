@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import XCTest
@testable import MediaKit

/// Ordinary files whose clock or track lengths are not exactly those of the requested export.
final class ClipTimeTests: XCTestCase {
    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediakit-clip-time-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
    }

    /// The joined pieces hold seconds 6 to 12 of a video, and every second has its own grey. The clip starts
    /// one second into the file, so it must show second 7.
    func testJoinedLaterPiecesAreCutFromTheStartOfTheFile() async throws {
        let source = workDir.appendingPathComponent("tail.mp4")
        try XCTUnwrap(Data(base64Encoded: Self.tail, options: .ignoreUnknownCharacters)).write(to: source)
        let asset = AVURLAsset(url: source)
        let track = try await asset.loadTracks(withMediaType: .video).first
        let length = try await asset.load(.duration).seconds
        let span = try await XCTUnwrap(track).load(.timeRange)
        print("CLIPTIME tail asset=\(length) track=\(span.start.seconds)+\(span.duration.seconds)")
        for start in [0.0, 1.0, 4.0] {
            let clip = try await AVAssetClipReader().exportClip(
                from: source, range: ClipRange(startSeconds: start, endSeconds: start + 1),
                outputURL: workDir.appendingPathComponent("clip-\(start).mp4"))
            let grey = try await Self.grey(of: clip, at: 0.5)
            print("CLIPTIME start=\(start) grey=\(grey)")
            XCTAssertEqual(grey, (18 * (6 + start)) * 255 / 219, accuracy: 9, "start \(start)")
        }
    }

    func testSoundShorterThanThePictureIsExtracted() async throws {
        let source = try await movie(video: 5, audio: 4.5)
        let length = try await AVURLAsset(url: source).load(.duration).seconds
        _ = try await AVAssetClipReader().exportClip(
            from: source, range: ClipRange(startSeconds: 0, endSeconds: length),
            outputURL: workDir.appendingPathComponent("sound.m4a"))
    }

    func testClipAtTheEndWithShorterSound() async throws {
        let source = try await movie(video: 5, audio: 4.5)
        _ = try await AVAssetClipReader().exportClip(
            from: source, range: ClipRange(startSeconds: 3, endSeconds: 5),
            outputURL: workDir.appendingPathComponent("end.mp4"))
    }

    /// Sites give the length in whole seconds, so the end of the slider can be after the end of the file.
    func testClipUpToARoundedLength() async throws {
        let source = try await movie(video: 4.5, audio: 4.5)
        _ = try await AVAssetClipReader().exportClip(
            from: source, range: ClipRange(startSeconds: 3, endSeconds: 5),
            outputURL: workDir.appendingPathComponent("rounded.mp4"))
    }

    /// The file is 1.5 s shorter than the clip needs, so it is incomplete.
    func testClipOfAnIncompleteFileIsRefused() async throws {
        let source = try await movie(video: 3.5, audio: 3.5)
        let output = workDir.appendingPathComponent("incomplete.mp4")
        do {
            _ = try await AVAssetClipReader().exportClip(
                from: source, range: ClipRange(startSeconds: 2, endSeconds: 5), outputURL: output)
            XCTFail("An incomplete clip was accepted")
        } catch MediaKitError.writerFailed {
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    /// Sound that was lost in the export, not in the source, is still refused.
    func testContractRefusesSoundShorterThanInTheSource() async throws {
        let source = try await movie(video: 5, audio: 3)
        try await MediaExportContract(duration: 5, video: true, audio: true, audioEnd: 3).verify(source)
        do {
            try await MediaExportContract(duration: 5, video: true, audio: true, audioEnd: 4.5).verify(source)
            XCTFail("Lost sound was accepted")
        } catch MediaKitError.writerFailed {}
    }

    /// A fragmented file with the "dash" brand, as video sites serve it.
    func testFragmentedSoundIsExtracted() async throws {
        let source = workDir.appendingPathComponent("dash.m4a")
        try XCTUnwrap(Data(base64Encoded: Self.sound, options: .ignoreUnknownCharacters)).write(to: source)
        let length = try await AVURLAsset(url: source).load(.duration).seconds
        print("CLIPTIME dash sound asset=\(length)")
        _ = try await AVAssetClipReader().exportClip(
            from: source, range: ClipRange(startSeconds: 0, endSeconds: length),
            outputURL: workDir.appendingPathComponent("sound.m4a"))
    }

    private func movie(video: Double, audio: Double) async throws -> URL {
        let picture = workDir.appendingPathComponent("v.mp4")
        let sound = workDir.appendingPathComponent("a.m4a")
        try await SyntheticMediaFactory.makeVideoMP4(at: picture, width: 160, height: 96, durationSeconds: video)
        try await SyntheticMediaFactory.makeAudioM4A(at: sound, durationSeconds: audio)
        return try await AVFoundationMuxer().merge(
            MuxRequest(videoURL: picture, audioURL: sound, outputURL: workDir.appendingPathComponent("movie.mp4")),
            onProgress: { _ in })
    }

    private static func grey(of url: URL, at seconds: Double) async throws -> Double {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: XCTUnwrap(image.colorSpace),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return try Double(XCTUnwrap(context.data).load(fromByteOffset: 1, as: UInt8.self))
    }

    // Made with ffmpeg: 64x48 H.264, a key frame every second, HLS pieces 3 and 4 of 4 after the init section.
    private static let tail = """
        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
        """

    // Made with ffmpeg: 3 s of a sine wave, AAC, one fragment per second.
    private static let sound = """
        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
        aQ==
        """
}
