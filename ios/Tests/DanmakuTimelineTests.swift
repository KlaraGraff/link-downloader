import MediaKit
import XCTest
@testable import LinkDownloader

final class DanmakuTimelineTests: XCTestCase {
    private let xml = Data("""
        <i><d p="2,5,25,16777215">fixed</d><d p="1,1,25,16777215">moving</d>
        <d p="20,6,25,16777215">reverse</d></i>
        """.utf8)

    func testBlockLevelFiltersNinthFieldBeforeSampling() throws {
        let data = Data("""
            <i><d p="0,1,25,1,0,0,a,10,4">low</d><d p="1,1,25,1,0,0,b,1,5">equal</d>
            <d p="2,1,25,1,0,0,c,2,10">high</d><d p="3,1,25,1">legacy</d>
            <d p="4,1,25,1,0,0,d,3,bad">invalid</d></i>
            """.utf8)
        var options = DanmakuOptions()
        let pixels = CGSize(width: 640, height: 360)
        func texts() throws -> [String] {
            try DanmakuTimeline(data: data, pixels: pixels, options: options).layout.items.map(\.text)
        }
        XCTAssertEqual(options.blockLevel, 0)
        options.stride = 1
        XCTAssertEqual(try texts(), ["low", "equal", "high", "legacy", "invalid"])
        options.blockLevel = 5
        XCTAssertEqual(try texts(), ["equal", "high"])
        options.stride = 2
        XCTAssertEqual(try texts(), ["equal"])
        options.blockLevel = 10
        XCTAssertEqual(try texts(), ["high"])
        let blocked = try DanmakuTimeline(data: xml, pixels: pixels, options: options).layout
        XCTAssertTrue(blocked.items.isEmpty)
        XCTAssertTrue(blocked.hasSourceItems)
        let saved = try JSONEncoder().encode(options)
        XCTAssertEqual(try JSONDecoder().decode(DanmakuOptions.self, from: saved).blockLevel, 10)
    }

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
