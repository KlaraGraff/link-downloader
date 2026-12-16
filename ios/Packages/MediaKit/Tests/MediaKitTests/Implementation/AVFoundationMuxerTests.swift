@preconcurrency import AVFoundation
import Foundation
import os
import XCTest
@testable import MediaKit

final class AVFoundationMuxerTests: XCTestCase {
    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediakit-muxer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDir {
            try? FileManager.default.removeItem(at: workDir)
        }
    }

    func testMergeH264AndAACProducesPlayableMP4AndReportsProgress() async throws {
        let videoURL = workDir.appendingPathComponent("v_h264.mp4")
        let audioURL = workDir.appendingPathComponent("a_aac.m4a")
        let outputURL = workDir.appendingPathComponent("merged_h264.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(at: videoURL, codec: .h264, width: 320, height: 180, fps: 24, durationSeconds: 2.0)
        try await SyntheticMediaFactory.makeAudioM4A(at: audioURL, durationSeconds: 2.0)

        let progressSamples = OSAllocatedUnfairLock(initialState: [Double]())
        let muxer = AVFoundationMuxer()
        let resultURL = try await muxer.merge(
            MuxRequest(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL),
            onProgress: { value in
                progressSamples.withLock { $0.append(value) }
            }
        )

        XCTAssertEqual(resultURL, outputURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))

        let recorded = progressSamples.withLock { $0 }
        XCTAssertFalse(recorded.isEmpty)
        XCTAssertEqual(recorded.last ?? 0, 1.0, accuracy: 0.001)

        let info = try await muxer.inspectMedia(at: outputURL)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.width, 320)
        XCTAssertEqual(info.height, 180)
        XCTAssertEqual(info.frameRate, 24, accuracy: 1.0)
        XCTAssertEqual(info.durationSeconds, 2.0, accuracy: 0.25)
        XCTAssertEqual(info.videoCodecFourCC, "avc1")
        XCTAssertEqual(info.audioCodecFourCC, "aac")
        XCTAssertGreaterThan(info.bitrateBitsPerSecond, 0)
        XCTAssertGreaterThan(info.fileSizeBytes, 0)
        XCTAssertFalse(info.hasDolbyVisionDVCC)
    }

    func testMergeHEVCAndAACProducesPlayableMP4() async throws {
        let videoURL = workDir.appendingPathComponent("v_hevc.mp4")
        let audioURL = workDir.appendingPathComponent("a_aac.m4a")
        let outputURL = workDir.appendingPathComponent("merged_hevc.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(at: videoURL, codec: .hevc, width: 320, height: 180, fps: 24, durationSeconds: 1.5)
        try await SyntheticMediaFactory.makeAudioM4A(at: audioURL, durationSeconds: 1.5)

        let muxer = AVFoundationMuxer()
        _ = try await muxer.merge(
            MuxRequest(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL),
            onProgress: { _ in }
        )

        let info = try await muxer.inspectMedia(at: outputURL)
        XCTAssertTrue(info.isPlayable)
        XCTAssertTrue(["hvc1", "hev1"].contains(info.videoCodecFourCC), "Unexpected HEVC FourCC: \(info.videoCodecFourCC)")
        XCTAssertEqual(info.audioCodecFourCC, "aac")
        XCTAssertEqual(info.durationSeconds, 1.5, accuracy: 0.25)
    }

    func testMergePreservesDolbyVisionDVCCBoxOnHEVCStream() async throws {
        let videoURL = workDir.appendingPathComponent("v_dv_hevc.mp4")
        let audioURL = workDir.appendingPathComponent("a_aac.m4a")
        let outputURL = workDir.appendingPathComponent("merged_dv.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(at: videoURL, codec: .hevc, width: 320, height: 180, fps: 24, durationSeconds: 1.2)
        try await SyntheticMediaFactory.makeAudioM4A(at: audioURL, durationSeconds: 1.2)

        // Inject a realistic Profile 8 (HDR10-compatible) dvcC box into the HEVC source video.
        let dvBox = SyntheticMediaFactory.makeDolbyVisionBox(boxType: "dvcC", profile: 8, level: 6, blSignalCompatibilityID: 1)
        let sourceConfig = DolbyVisionConfiguration(entryType: "hvc1", boxType: "dvcC", boxData: dvBox)
        try DolbyVisionPatcher.restore(sourceConfig, into: videoURL)
        XCTAssertTrue(DolbyVisionPatcher.hasDolbyVisionBox(in: videoURL))

        let muxer = AVFoundationMuxer()
        _ = try await muxer.merge(
            MuxRequest(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL, preserveDolbyVision: true),
            onProgress: { _ in }
        )

        XCTAssertTrue(DolbyVisionPatcher.hasDolbyVisionBox(in: outputURL), "Output MP4 must preserve dvcC box")
        let parsed = try XCTUnwrap(DolbyVisionPatcher.find(in: outputURL))
        XCTAssertEqual(parsed.profile, 8)
        XCTAssertTrue(parsed.isBaseLayerCompatible)

        let info = try await muxer.inspectMedia(at: outputURL)
        XCTAssertTrue(info.hasDolbyVisionDVCC)
        XCTAssertTrue(info.isHDR)
        XCTAssertTrue(info.isPlayable)
    }

    func testDolbyVisionConfigurationProfileCompatibilityFlags() {
        let profile5 = DolbyVisionConfiguration(
            entryType: "dvh1",
            boxType: "dvcC",
            boxData: SyntheticMediaFactory.makeDolbyVisionBox(profile: 5, blSignalCompatibilityID: 0)
        )
        XCTAssertEqual(profile5.profile, 5)
        XCTAssertFalse(profile5.isBaseLayerCompatible)

        let profile8 = DolbyVisionConfiguration(
            entryType: "hvc1",
            boxType: "dvcC",
            boxData: SyntheticMediaFactory.makeDolbyVisionBox(profile: 8, blSignalCompatibilityID: 1)
        )
        XCTAssertEqual(profile8.profile, 8)
        XCTAssertTrue(profile8.isBaseLayerCompatible)
    }

    func testRemuxFragmentedMP4ProducesStandardPlayableMP4() async throws {
        let fmp4URL = workDir.appendingPathComponent("input_frag.mp4")
        let outputURL = workDir.appendingPathComponent("remuxed.mp4")

        try await SyntheticMediaFactory.makeMuxedMP4(
            at: fmp4URL,
            codec: .h264,
            width: 320,
            height: 180,
            fps: 24,
            durationSeconds: 2.0,
            fragmentInterval: CMTime(seconds: 0.5, preferredTimescale: 600)
        )

        let rawBytes = try Data(contentsOf: fmp4URL)
        XCTAssertNotNil(rawBytes.range(of: Data("moof".utf8)), "Input should contain MP4 fragments (moof)")

        let muxer = AVFoundationMuxer()
        let finalProgress = OSAllocatedUnfairLock(initialState: 0.0)
        let remuxed = try await muxer.remuxFragmentedMP4(inputURL: fmp4URL, outputURL: outputURL) { p in
            finalProgress.withLock { $0 = max($0, p) }
        }

        XCTAssertEqual(remuxed, outputURL)
        XCTAssertEqual(finalProgress.withLock { $0 }, 1.0, accuracy: 0.001)

        let info = try await muxer.inspectMedia(at: outputURL)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.width, 320)
        XCTAssertEqual(info.height, 180)
        XCTAssertEqual(info.videoCodecFourCC, "avc1")
        XCTAssertEqual(info.audioCodecFourCC, "aac")
        XCTAssertEqual(info.durationSeconds, 2.0, accuracy: 0.25)
    }

    func testMergeCancellationCleansUpPartialFile() async throws {
        let videoURL = workDir.appendingPathComponent("v_cancel.mp4")
        let audioURL = workDir.appendingPathComponent("a_cancel.m4a")
        let outputURL = workDir.appendingPathComponent("cancelled_out.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(at: videoURL, durationSeconds: 1.5)
        try await SyntheticMediaFactory.makeAudioM4A(at: audioURL, durationSeconds: 1.5)

        let muxer = AVFoundationMuxer()
        let task = Task {
            try await muxer.merge(MuxRequest(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL), onProgress: { _ in })
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected MediaKitError.cancelled")
        } catch let error as MediaKitError {
            XCTAssertEqual(error, .cancelled)
        } catch is CancellationError {
            // Acceptable structured cancellation error
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path), "Partial file must be cleaned up on cancellation")
    }

    func testIsMPEGTSDetectsSyncBytesAndRejectsNonTS() throws {
        let muxer = AVFoundationMuxer()

        let tsURL = workDir.appendingPathComponent("stream.mp4") // Intentionally misnamed .mp4
        var tsBytes = Data(repeating: 0x00, count: 564)
        tsBytes[0] = 0x47
        tsBytes[188] = 0x47
        tsBytes[376] = 0x47
        try tsBytes.write(to: tsURL)
        XCTAssertTrue(muxer.isMPEGTS(at: tsURL))

        let badURL = workDir.appendingPathComponent("fake.ts")
        let mp4Header = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70] + [UInt8](repeating: 0, count: 400))
        try mp4Header.write(to: badURL)
        XCTAssertFalse(muxer.isMPEGTS(at: badURL))

        let missingURL = workDir.appendingPathComponent("does_not_exist.ts")
        XCTAssertFalse(muxer.isMPEGTS(at: missingURL))
    }

    func testMergeAbortsHealthyTrackEarlyWhenOtherTrackFails() async throws {
        let videoURL = workDir.appendingPathComponent("v_fail.mp4")
        let audioURL = workDir.appendingPathComponent("a_long.m4a")
        let outputURL = workDir.appendingPathComponent("aborted_out.mp4")

        // 2s video + 15s AAC audio (~646 AAC packets). Fail video on sample #2 and verify
        // the healthy audio track aborts early via shared `finishClosures` instead of spinning
        // through all ~646 frames.
        try await SyntheticMediaFactory.makeVideoMP4(at: videoURL, codec: .h264, width: 320, height: 180, fps: 24, durationSeconds: 2.0)
        try await SyntheticMediaFactory.makeAudioM4A(at: audioURL, durationSeconds: 15.0)

        let videoCount = OSAllocatedUnfairLock(initialState: 0)
        let audioSamplesCopied = OSAllocatedUnfairLock(initialState: 0)
        let muxer = AVFoundationMuxer(
            appendSample: { mediaType, input, sample in
                if mediaType == .video {
                    let count = videoCount.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if count == 2 {
                        return false
                    }
                } else if mediaType == .audio {
                    // Slight per-sample pacing makes early cross-track abort deterministic even on fast CPUs.
                    Thread.sleep(forTimeInterval: 0.002)
                }
                return input.append(sample)
            },
            onSampleCopied: { mediaType in
                if mediaType == .audio {
                    audioSamplesCopied.withLock { $0 += 1 }
                }
            }
        )

        let started = CFAbsoluteTimeGetCurrent()
        do {
            _ = try await muxer.merge(
                MuxRequest(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL),
                onProgress: { _ in }
            )
            XCTFail("Expected merge to fail when video track append returns false")
        } catch let error as MediaKitError {
            XCTAssertNotEqual(error, .cancelled)
        } catch {
            XCTFail("Expected MediaKitError from failed track, got \(type(of: error)): \(error)")
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - started

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: outputURL.path),
            "Partial output must be removed when a track fails"
        )
        let copiedAudioFrames = audioSamplesCopied.withLock { $0 }
        XCTAssertLessThan(
            copiedAudioFrames,
            100,
            "Healthy audio track must stop early when video track fails instead of reading all ~646 frames (copied=\(copiedAudioFrames))"
        )
        XCTAssertLessThan(elapsed, 2.0, "Cross-track early abort should finish rapidly")
    }

    func testMergeDegradesGracefullyWhenDolbyVisionRestoreFails() async throws {
        let videoURL = workDir.appendingPathComponent("v_dv_degrade.mp4")
        let audioURL = workDir.appendingPathComponent("a_dv_degrade.m4a")
        let outputURL = workDir.appendingPathComponent("merged_dv_degrade.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(at: videoURL, codec: .hevc, width: 320, height: 180, fps: 24, durationSeconds: 1.2)
        try await SyntheticMediaFactory.makeAudioM4A(at: audioURL, durationSeconds: 1.2)

        let dvBox = SyntheticMediaFactory.makeDolbyVisionBox(boxType: "dvcC", profile: 8, level: 6, blSignalCompatibilityID: 1)
        let sourceConfig = DolbyVisionConfiguration(entryType: "hvc1", boxType: "dvcC", boxData: dvBox)
        try DolbyVisionPatcher.restore(sourceConfig, into: videoURL)
        XCTAssertTrue(DolbyVisionPatcher.hasDolbyVisionBox(in: videoURL))

        let recordedNotes = OSAllocatedUnfairLock(initialState: [String]())
        let muxer = AVFoundationMuxer(
            restoreDolbyVision: { _, _ in
                throw MediaKitError.writerFailed("模拟 moov 超限导致补写失败")
            },
            hasDolbyVisionBox: { _ in false },
            onNote: { note in
                recordedNotes.withLock { $0.append(note) }
            }
        )

        let resultURL = try await muxer.merge(
            MuxRequest(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL, preserveDolbyVision: true),
            onProgress: { _ in }
        )

        XCTAssertEqual(resultURL, outputURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path), "Playable HDR output must be kept when DV restore fails")

        let notes = recordedNotes.withLock { $0 }
        XCTAssertEqual(notes, [AVFoundationMuxer.dolbyVisionFallbackNote])

        let info = try await muxer.inspectMedia(at: outputURL)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.audioCodecFourCC, "aac")
        XCTAssertGreaterThan(info.fileSizeBytes, 0)
    }
}
