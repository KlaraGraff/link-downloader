@preconcurrency import AVFoundation
import Foundation
import XCTest
@testable import MediaKit

final class WriterPumpTests: XCTestCase {
    func testWriterCancellationWhileNeitherInputIsReady() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.add(AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96
        ]))
        writer.add(AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1, AVSampleRateKey: 44100
        ]))
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let registered = expectation(description: "Registered")
        let finished = expectation(description: "Finished")
        registered.expectedFulfillmentCount = 2
        finished.expectedFulfillmentCount = 2
        finished.assertForOverFulfill = true
        let tracks = writer.inputs.map { input in
            WriterTrack(queue: DispatchQueue(label: "backpressure"), request: { _ in registered.fulfill() },
                        ready: { false }, appendNext: { XCTFail("Unexpected append"); return false },
                        finish: { aborted in
                            XCTAssertTrue(aborted)
                            input.markAsFinished()
                            finished.fulfill()
                        })
        }
        let task = Task { try await WriterTrack.run(tracks, writer: writer) }
        await fulfillment(of: [registered], timeout: 2)
        writer.cancelWriting()
        await fulfillment(of: [finished], timeout: 2)
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected writer failure")
        } catch MediaKitError.writerFailed { }
    }

    func testAppendFailureFinishesNeverReadySiblingExactlyOnce() async {
        let finished = expectation(description: "Both tracks finish once")
        finished.expectedFulfillmentCount = 2
        finished.assertForOverFulfill = true
        let tracks = [true, false].map { ready in
            let queue = DispatchQueue(label: "writer-test")
            return WriterTrack(queue: queue, request: { callback in
                if ready { queue.async(execute: callback) }
            }, ready: { ready }, appendNext: {
                throw MediaKitError.writerFailed("append")
            }, finish: { aborted in
                XCTAssertTrue(aborted)
                finished.fulfill()
            })
        }
        let task = Task { try await WriterTrack.run(tracks) }
        await fulfillment(of: [finished], timeout: 1)
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected append error")
        } catch {
            XCTAssertEqual(error as? MediaKitError, .writerFailed("append"))
        }
    }
}
