import AVFoundation
import Foundation
import XCTest
@testable import MediaKit

final class PhotoMovieMakerTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("photo-movie-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func movie(width: Int, height: Int, seconds: Double) async throws -> (photo: URL, audio: URL, video: URL) {
        let photo = folder.appendingPathComponent("a.jpg"), audio = folder.appendingPathComponent("a.m4a")
        try SyntheticMediaFactory.makeStillImage(at: photo, width: width, height: height)
        try await SyntheticMediaFactory.makeAudioM4A(at: audio, durationSeconds: seconds)
        let output = folder.appendingPathComponent("photo.mp4")
        return (photo, audio, try await PhotoMovieMaker.make(photo: photo, audio: audio, output: output))
    }

    func testPictureLastsAsLongAsTheSoundAndMergesWithIt() async throws {
        let made = try await movie(width: 2160, height: 3840, seconds: 2.3)
        let merged = folder.appendingPathComponent("merged.mp4")
        _ = try await AVFoundationMuxer().merge(
            MuxRequest(videoURL: made.video, audioURL: made.audio, outputURL: merged), onProgress: { _ in })
        let asset = AVURLAsset(url: merged)
        let video = try await XCTUnwrapAsync(try await asset.loadTracks(withMediaType: .video).first)
        let audio = try await XCTUnwrapAsync(try await asset.loadTracks(withMediaType: .audio).first)
        let size = try await video.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 1080, height: 1920))
        let seconds = (try await video.load(.timeRange).duration.seconds, try await audio.load(.timeRange).duration.seconds)
        XCTAssertEqual(seconds.0, seconds.1, accuracy: 0.1)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
    }

    func testSmallAndOddPicturesStillEncode() async throws {
        let made = try await movie(width: 301, height: 41, seconds: 0.3)
        let track = try await XCTUnwrapAsync(try await AVURLAsset(url: made.video).loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 302, height: 128))
    }

    func testUnreadableSoundOrPictureFailsWithoutLeavingAFile() async throws {
        let good = try await movie(width: 64, height: 64, seconds: 0.3)
        let bad = folder.appendingPathComponent("bad")
        try Data("not media".utf8).write(to: bad)
        let output = folder.appendingPathComponent("none.mp4")
        for (photo, audio) in [(bad, good.audio), (good.photo, bad)] {
            do {
                _ = try await PhotoMovieMaker.make(photo: photo, audio: audio, output: output)
                XCTFail("expected an error")
            } catch {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testCancelledWorkReportsCancelled() async throws {
        let good = try await movie(width: 64, height: 64, seconds: 0.3)
        let output = folder.appendingPathComponent("none.mp4")
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PhotoMovieMaker.make(photo: good.photo, audio: good.audio, output: output)
        }
        do {
            _ = try await work.value
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertEqual(error as? MediaKitError, .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }

    func testAnEncoderTakenAwayBySystemIsAnInterruption() {
        XCTAssertEqual(PhotoMovieMaker.failure(AVError(.operationInterrupted), "x"), .interrupted)
        XCTAssertEqual(PhotoMovieMaker.failure(nil, "x"), .writerFailed("x"))
    }
}
