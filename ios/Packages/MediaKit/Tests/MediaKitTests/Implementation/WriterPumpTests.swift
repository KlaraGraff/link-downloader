import Foundation
import XCTest
@testable import MediaKit

final class WriterPumpTests: XCTestCase {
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
