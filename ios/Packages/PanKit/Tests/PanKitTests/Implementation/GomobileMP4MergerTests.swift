import Foundation
import os
import XCTest
@testable import PanKit

final class GomobileMP4MergerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gomobile-mp4-merger-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeISOBMFFHeader(to url: URL, boxSize: UInt32 = 24) throws {
        var bytes = Data()
        var beSize = boxSize.bigEndian
        withUnsafeBytes(of: &beSize) { bytes.append(contentsOf: $0) }
        bytes.append(contentsOf: "ftypisom".utf8)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: 12))
        try bytes.write(to: url)
    }

    func testIsISOBMFFDetectsFtypAndRejectsOtherFormats() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let standardMP4 = dir.appendingPathComponent("standard.mp4")
        try writeISOBMFFHeader(to: standardMP4, boxSize: 24)
        XCTAssertTrue(GomobileMP4Merger.isISOBMFF(at: standardMP4))

        let extendedMP4 = dir.appendingPathComponent("extended.m4s")
        try writeISOBMFFHeader(to: extendedMP4, boxSize: 1)
        XCTAssertTrue(GomobileMP4Merger.isISOBMFF(at: extendedMP4))

        let invalidSize = dir.appendingPathComponent("badsize.mp4")
        try writeISOBMFFHeader(to: invalidSize, boxSize: 4)
        XCTAssertFalse(GomobileMP4Merger.isISOBMFF(at: invalidSize))

        let webm = dir.appendingPathComponent("clip.webm")
        try Data([0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81, 0x01, 0x42, 0xF7, 0x81]).write(to: webm)
        XCTAssertFalse(GomobileMP4Merger.isISOBMFF(at: webm))

        let ts = dir.appendingPathComponent("stream.ts")
        try Data([0x47, 0x40, 0x00, 0x10, 0x00, 0x00, 0xB0, 0x0D]).write(to: ts)
        XCTAssertFalse(GomobileMP4Merger.isISOBMFF(at: ts))

        let tiny = dir.appendingPathComponent("tiny.mp4")
        try Data([0x00, 0x00, 0x00, 0x10, 0x66, 0x74]).write(to: tiny)
        XCTAssertFalse(GomobileMP4Merger.isISOBMFF(at: tiny))

        let missing = dir.appendingPathComponent("missing.mp4")
        XCTAssertFalse(GomobileMP4Merger.isISOBMFF(at: missing))
    }

    func testMergeReportsThrottledMonotonicProgressAndFinishesAtOne() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("video.m4s")
        let audioURL = dir.appendingPathComponent("audio.m4s")
        let outputURL = dir.appendingPathComponent("merged.mp4")
        try writeISOBMFFHeader(to: videoURL)
        try writeISOBMFFHeader(to: audioURL)

        let clock = OSAllocatedUnfairLock<TimeInterval>(initialState: 100.0)
        let emitted = OSAllocatedUnfairLock<[Double]>(initialState: [])

        let merger = GomobileMP4Merger(
            minProgressInterval: 0.25,
            uptimeProvider: { clock.withLock { $0 } },
            merge: { _, _, outPath, onProgress in
                XCTAssertFalse(Thread.isMainThread, "Merge hook must not run on the main thread")
                XCTAssertTrue(onProgress(0.0))

                clock.withLock { $0 = 100.05 }
                XCTAssertTrue(onProgress(0.10)) // throttled

                clock.withLock { $0 = 100.15 }
                XCTAssertTrue(onProgress(0.25)) // throttled

                clock.withLock { $0 = 100.30 }
                XCTAssertTrue(onProgress(0.50)) // emitted (dt = 0.30 >= 0.25)

                clock.withLock { $0 = 100.60 }
                XCTAssertTrue(onProgress(0.40)) // backwards -> ignored

                clock.withLock { $0 = 100.65 }
                XCTAssertTrue(onProgress(.nan)) // non-finite -> ignored

                clock.withLock { $0 = 100.70 }
                XCTAssertTrue(onProgress(0.80)) // emitted (dt = 0.40 >= 0.25)

                clock.withLock { $0 = 100.72 }
                XCTAssertTrue(onProgress(1.0)) // final 1.0 always emitted immediately

                try Data("merged-bytes".utf8).write(to: URL(fileURLWithPath: outPath))
            }
        )

        let result = try await merger.merge(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL) { fraction in
            emitted.withLock { $0.append(fraction) }
        }

        XCTAssertEqual(result, outputURL)
        XCTAssertEqual(emitted.withLock { $0 }, [0.0, 0.50, 0.80, 1.0])
    }

    func testMergeMapsCooperativeCancellationToCancellationErrorAndCleansOutput() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("video.m4s")
        let audioURL = dir.appendingPathComponent("audio.m4s")
        let outputURL = dir.appendingPathComponent("merged.mp4")
        try writeISOBMFFHeader(to: videoURL)
        try writeISOBMFFHeader(to: audioURL)

        let hookEntered = expectation(description: "Go merge hook started")
        let allowSecondProgress = DispatchSemaphore(value: 0)
        let sawFalseFromPredicate = OSAllocatedUnfairLock<Bool>(initialState: false)

        let merger = GomobileMP4Merger(minProgressInterval: 0) { _, _, outPath, onProgress in
            try Data("partial".utf8).write(to: URL(fileURLWithPath: outPath))
            _ = onProgress(0.1)
            hookEntered.fulfill()
            _ = allowSecondProgress.wait(timeout: .now() + 5)
            let keepGoing = onProgress(0.5)
            if !keepGoing {
                sawFalseFromPredicate.withLock { $0 = true }
                throw PanEngineError.transportError("remux: merge cancelled")
            }
        }

        let task = Task {
            try await merger.merge(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL) { _ in }
        }

        await fulfillment(of: [hookEntered], timeout: 5)
        task.cancel()
        allowSecondProgress.signal()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertTrue(sawFalseFromPredicate.withLock { $0 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path), "Partial output should be cleaned on cancel")
        XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path), "Source video must be preserved")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path), "Source audio must be preserved")
    }

    func testMergeAlreadyCancelledBeforeStartSkipsHook() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let hookCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let merger = GomobileMP4Merger { _, _, _, _ in
            hookCalled.withLock { $0 = true }
        }

        let task = Task<URL, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await merger.merge(
                videoURL: dir.appendingPathComponent("v.mp4"),
                audioURL: dir.appendingPathComponent("a.m4a"),
                outputURL: dir.appendingPathComponent("o.mp4")
            ) { _ in }
        }

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        }
        XCTAssertFalse(hookCalled.withLock { $0 })
    }

    func testMergePropagatesHookErrorWithoutTouchingSources() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("video.m4s")
        let audioURL = dir.appendingPathComponent("audio.m4s")
        let outputURL = dir.appendingPathComponent("merged.mp4")
        try writeISOBMFFHeader(to: videoURL)
        try writeISOBMFFHeader(to: audioURL)

        let merger = GomobileMP4Merger { _, _, _, _ in
            throw PanEngineError.transportError("corrupt moov")
        }

        do {
            _ = try await merger.merge(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL) { _ in }
            XCTFail("Expected transportError")
        } catch PanEngineError.transportError(let msg) {
            XCTAssertEqual(msg, "corrupt moov")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
    }
}
