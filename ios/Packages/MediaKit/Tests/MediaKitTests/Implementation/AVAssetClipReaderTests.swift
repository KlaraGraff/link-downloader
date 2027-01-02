@preconcurrency import AVFoundation
import Foundation
import os
import XCTest
@testable import MediaKit

final class AVAssetClipReaderTests: XCTestCase {
    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediakit-clip-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDir {
            try? FileManager.default.removeItem(at: workDir)
        }
    }

    private final class SpyClipByteSource: ClipByteSource, @unchecked Sendable {
        let data: Data
        let contentTypeUTI: String
        var totalBytes: Int64 { Int64(data.count) }

        private let stateLock = OSAllocatedUnfairLock(initialState: State())
        private struct State {
            var readRanges: [(Int64, Int64)] = []
            var totalBytesRead: Int64 = 0
            var closeCount: Int = 0
        }

        var readCallCount: Int { stateLock.withLock { $0.readRanges.count } }
        var totalBytesRead: Int64 { stateLock.withLock { $0.totalBytesRead } }
        var closeCount: Int { stateLock.withLock { $0.closeCount } }

        private let delay: Duration

        init(data: Data, contentTypeUTI: String = "public.mpeg-4", delay: Duration = .zero) {
            self.data = data
            self.delay = delay
            self.contentTypeUTI = contentTypeUTI
        }

        func readRange(start: Int64, end: Int64) async throws -> Data {
            let lower = max(0, min(Int(start), data.count))
            let upper = max(lower, min(Int(end), data.count))
            let slice = data.subdata(in: lower..<upper)
            stateLock.withLock { s in
                s.readRanges.append((start, end))
                s.totalBytesRead += Int64(slice.count)
            }
            if delay > .zero { try await Task.sleep(for: delay) }
            return slice
        }

        func close() async {
            stateLock.withLock { $0.closeCount += 1 }
        }
    }

    func testContractRejectsWholeMovieWrongTracksAndDisguisedContainer() async throws {
        let url = workDir.appendingPathComponent("source.mp4")
        try await SyntheticMediaFactory.makeVideoMP4(at: url, codec: .h264, width: 160, height: 96,
                                                      fps: 24, durationSeconds: 2)
        for contract in [MediaExportContract(duration: 1, video: true, audio: false),
                         MediaExportContract(duration: 2, video: true, audio: true)] {
            do {
                try await contract.verify(url)
                XCTFail("Invalid output accepted")
            } catch MediaKitError.writerFailed { }
        }
        var bytes = try Data(contentsOf: url)
        bytes.replaceSubrange(8..<12, with: "qt  ".utf8)
        try bytes.write(to: url)
        do {
            try await MediaExportContract(duration: 2, video: true, audio: false).verify(url)
            XCTFail("Wrong container accepted")
        } catch { }
    }

    func testM4ASelectionDiscardsCombinedVideo() async throws {
        let source = workDir.appendingPathComponent("combined.mp4")
        try await SyntheticMediaFactory.makeMuxedMP4(at: source, codec: .h264, width: 160, height: 96,
                                                      fps: 24, durationSeconds: 2)
        let output = try await AVAssetClipReader().exportClip(
            from: source, range: ClipRange(startSeconds: 0, endSeconds: 2),
            outputURL: workDir.appendingPathComponent("audio.m4a"))
        let asset = AVURLAsset(url: output)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(audio.count, 1)
        XCTAssertTrue(video.isEmpty)
        XCTAssertEqual(String(decoding: try Data(contentsOf: output)[4..<12], as: UTF8.self), "ftypM4A ")
    }

    func testClipRejectsMissingSecondTrackAndClosesReaders() async throws {
        let source = workDir.appendingPathComponent("video.mp4")
        try await SyntheticMediaFactory.makeVideoMP4(at: source, codec: .h264, width: 160, height: 96,
                                                      fps: 24, durationSeconds: 2)
        let video = SpyClipByteSource(data: try Data(contentsOf: source))
        let wrongAudio = SpyClipByteSource(data: video.data)
        let output = workDir.appendingPathComponent("missing-audio.mp4")
        do {
            _ = try await AVAssetClipReader().exportRemoteClip(
                RemoteClipRequest(videoSource: video, audioSource: wrongAudio,
                                  range: ClipRange(startSeconds: 0, endSeconds: 1), outputURL: output),
                onProgress: { _ in })
            XCTFail("A dual-stream request must retain both tracks")
        } catch MediaKitError.missingTrack { }
        XCTAssertEqual(video.closeCount, 1)
        XCTAssertEqual(wrongAudio.closeCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testExportLocalClipTrimsDurationAndRemainsPlayable() async throws {
        let sourceURL = workDir.appendingPathComponent("source_3s.mp4")
        let clipURL = workDir.appendingPathComponent("local_clip.mp4")

        try await SyntheticMediaFactory.makeMuxedMP4(
            at: sourceURL,
            codec: .h264,
            width: 320,
            height: 180,
            fps: 24,
            durationSeconds: 3.0
        )

        let reader = AVAssetClipReader()
        let out = try await reader.exportClip(
            from: sourceURL,
            range: ClipRange(startSeconds: 1.0, endSeconds: 2.2),
            outputURL: clipURL
        )

        XCTAssertEqual(out, clipURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clipURL.path))

        let info = try await AVFoundationMuxer().inspectMedia(at: clipURL)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.width, 320)
        XCTAssertEqual(info.height, 180)
        XCTAssertEqual(info.videoCodecFourCC, "avc1")
        XCTAssertEqual(info.audioCodecFourCC, "aac")
        // Passthrough starts at nearest keyframe (every 1.0s in factory), so clipped duration is ~1.2s (definitely < 2.3s).
        XCTAssertGreaterThanOrEqual(info.durationSeconds, 0.9)
        XCTAssertLessThanOrEqual(info.durationSeconds, 2.3)
    }

    func testExportRemoteClipSingleStreamReadsRangesAndClosesSource() async throws {
        let sourceURL = workDir.appendingPathComponent("remote_src_3s.mp4")
        let clipURL = workDir.appendingPathComponent("remote_clip.mp4")

        try await SyntheticMediaFactory.makeMuxedMP4(
            at: sourceURL,
            codec: .h264,
            width: 320,
            height: 180,
            fps: 24,
            durationSeconds: 3.0
        )

        let bytes = try Data(contentsOf: sourceURL)
        let spy = SpyClipByteSource(data: bytes, contentTypeUTI: "public.mpeg-4")
        let maxProgress = OSAllocatedUnfairLock(initialState: 0.0)

        let reader = AVAssetClipReader()
        let out = try await reader.exportRemoteClip(
            RemoteClipRequest(
                videoSource: spy,
                audioSource: nil,
                range: ClipRange(startSeconds: 1.0, endSeconds: 2.2),
                outputURL: clipURL
            ),
            onProgress: { p in
                maxProgress.withLock { $0 = max($0, p) }
            }
        )

        XCTAssertEqual(out, clipURL)
        XCTAssertGreaterThan(spy.readCallCount, 0, "AVAssetResourceLoaderDelegate must read via ClipByteSource")
        XCTAssertEqual(spy.closeCount, 1, "ClipByteSource.close() must be called after export")
        XCTAssertEqual(maxProgress.withLock { $0 }, 1.0, accuracy: 0.001)

        let info = try await AVFoundationMuxer().inspectMedia(at: clipURL)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.videoCodecFourCC, "avc1")
        XCTAssertEqual(info.audioCodecFourCC, "aac")
        XCTAssertGreaterThanOrEqual(info.durationSeconds, 0.9)
        XCTAssertLessThanOrEqual(info.durationSeconds, 2.3)
    }

    func testExportRemoteClipSeparateVideoAndAudioSources() async throws {
        let vURL = workDir.appendingPathComponent("remote_v.mp4")
        let aURL = workDir.appendingPathComponent("remote_a.m4a")
        let clipURL = workDir.appendingPathComponent("remote_muxed_clip.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(at: vURL, codec: .h264, width: 320, height: 180, fps: 24, durationSeconds: 3.0)
        try await SyntheticMediaFactory.makeAudioM4A(at: aURL, durationSeconds: 3.0)

        let videoSpy = SpyClipByteSource(data: try Data(contentsOf: vURL), contentTypeUTI: "public.mpeg-4")
        let audioSpy = SpyClipByteSource(data: try Data(contentsOf: aURL), contentTypeUTI: "public.mpeg-4-audio")

        let reader = AVAssetClipReader()
        let out = try await reader.exportRemoteClip(
            RemoteClipRequest(
                videoSource: videoSpy,
                audioSource: audioSpy,
                range: ClipRange(startSeconds: 1.0, endSeconds: 2.2),
                outputURL: clipURL
            ),
            onProgress: { _ in }
        )

        XCTAssertEqual(out, clipURL)
        XCTAssertGreaterThan(videoSpy.readCallCount, 0)
        XCTAssertGreaterThan(audioSpy.readCallCount, 0)
        XCTAssertEqual(videoSpy.closeCount, 1)
        XCTAssertEqual(audioSpy.closeCount, 1)

        let info = try await AVFoundationMuxer().inspectMedia(at: clipURL)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.videoCodecFourCC, "avc1")
        XCTAssertEqual(info.audioCodecFourCC, "aac")
        XCTAssertGreaterThanOrEqual(info.durationSeconds, 0.9)
        XCTAssertLessThanOrEqual(info.durationSeconds, 2.3)
    }

    /// The part of the file outside the clip stays on the server, and the clip takes fewer requests than one per 256 KB.
    func testRemoteClipFromALongVideoReadsOnlyItsPartInFewRequests() async throws {
        let sourceURL = workDir.appendingPathComponent("long.mp4")
        try await SyntheticMediaFactory.makeVideoMP4(at: sourceURL, width: 640, height: 360, durationSeconds: 60,
                                                     bitRate: 6_000_000)
        let spy = SpyClipByteSource(data: try Data(contentsOf: sourceURL), delay: .milliseconds(20))
        let out = try await AVAssetClipReader().exportRemoteClip(
            RemoteClipRequest(videoSource: spy, audioSource: nil, range: ClipRange(startSeconds: 20, endSeconds: 40),
                              outputURL: workDir.appendingPathComponent("long_clip.mp4")),
            onProgress: { _ in })
        let clipBytes = Int64(try Data(contentsOf: out).count)
        print("CLIPSPEED requests=\(spy.readCallCount) read=\(spy.totalBytesRead) file=\(spy.totalBytes) clip=\(clipBytes)")

        XCTAssertGreaterThan(clipBytes, 5 * 1024 * 1024, "The clip is too small to show a difference")
        XCTAssertLessThan(spy.totalBytesRead, clipBytes + 4 * 1024 * 1024)
        XCTAssertLessThan(Int64(spy.readCallCount), spy.totalBytesRead / (256 * 1024) * 3 / 4)
    }

    func testExportLocalClipRejectsInvalidRange() async throws {
        let sourceURL = workDir.appendingPathComponent("short.mp4")
        try await SyntheticMediaFactory.makeVideoMP4(at: sourceURL, durationSeconds: 1.0)

        let reader = AVAssetClipReader()
        do {
            _ = try await reader.exportClip(
                from: sourceURL,
                range: ClipRange(startSeconds: 2.0, endSeconds: 1.0),
                outputURL: workDir.appendingPathComponent("bad.mp4")
            )
            XCTFail("Expected invalid range error")
        } catch let error as MediaKitError {
            if case .unreadableInput = error {
                // Expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }
}
