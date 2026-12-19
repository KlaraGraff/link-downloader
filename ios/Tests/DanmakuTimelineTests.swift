import MediaKit
import XCTest
@testable import LinkDownloader

final class DanmakuTimelineTests: XCTestCase {
    private let xml = Data("""
        <i><d p="2,5,25,16777215">fixed</d><d p="1,1,25,16777215">moving</d>
        <d p="20,6,25,16777215">reverse</d></i>
        """.utf8)

    func testWindowIncludesStartAndExcludesEnd() throws {
        let layout = try DanmakuLayoutParser.parseXML(data: xml, videoWidth: 640, videoHeight: 360)
        XCTAssertEqual(layout.visibleIndices(at: 0), [])
        XCTAssertEqual(layout.visibleIndices(at: 1), [0])
        XCTAssertEqual(layout.visibleIndices(at: 2), [0, 1])
        XCTAssertEqual(layout.visibleIndices(at: 6), [0])
        XCTAssertEqual(layout.visibleIndices(at: 9), [])
        XCTAssertEqual(layout.visibleIndices(at: 20), [2])
        XCTAssertEqual(layout.visibleIndices(at: 28), [])
    }

    func testPausedClockAndSeeking() async throws {
        var options = DanmakuOptions()
        options.stride = 1
        let timeline = try DanmakuTimeline(data: xml, pixels: CGSize(width: 640, height: 360), options: options)
        let layout = timeline.layout
        let first = await timeline.sprites(at: 3)
        let moving = try XCTUnwrap(first[0])
        let original = moving.origin(at: 3, item: layout.items[0], layout: layout)
        XCTAssertEqual(original, moving.origin(at: 3, item: layout.items[0], layout: layout))
        XCTAssertLessThan(moving.origin(at: 4, item: layout.items[0], layout: layout).x, original.x)
        let forward = await timeline.sprites(at: 21)
        XCTAssertEqual(Array(forward.keys), [2])
        let back = await timeline.sprites(at: 3)
        XCTAssertEqual(back[0]?.origin(at: 3, item: layout.items[0], layout: layout), original)
    }
}
