import CoreGraphics
import Foundation
import XCTest
@testable import MediaKit

final class DanmakuTimelineTests: XCTestCase {
    private let xml = Data("""
        <i><d p="2,5,25,16777215">fixed</d><d p="1,1,25,16777215">moving</d>
        <d p="20,6,25,16777215">reverse</d></i>
        """.utf8)

    func testOriginalAndSegmentXMLFilterThenSampleAndPreserveSource() throws {
        let raw = Data("""
            <i><d p="0.1,1,25,16777215,1700000000,0,abc,1,4">原始</d>
            <d p="0.2,1,25,16777215,1700000000,0,abc,2,5">equal</d>
            <d p="0.3,5,25,16711680,1700000000,0,abc,3,9">top</d></i>
            """.utf8)
        let segment = Data(#"<i><chatserver>chat.bilibili.com</chatserver><source>seg.so</source><d p="1,1,25,16777215,0,0,,4,11">真快&lt;啊</d></i>"#.utf8)
        var options = DanmakuOptions()
        options.stride = 1
        let rawLayout = try DanmakuTimeline(data: raw, pixels: CGSize(width: 640, height: 360), options: options).layout
        XCTAssertEqual(rawLayout.items.map(\.text), ["原始", "equal", "top"])
        XCTAssertEqual(rawLayout.items.map(\.kind), [.scroll, .scroll, .top])
        options.blockLevel = 5
        options.stride = 2
        let sampled = try DanmakuTimeline(data: raw, pixels: CGSize(width: 640, height: 360), options: options).layout
        XCTAssertEqual(sampled.items.map(\.text), ["equal"])
        let segmentTimeline = try DanmakuTimeline(data: segment, pixels: CGSize(width: 640, height: 360), options: options)
        XCTAssertEqual(segmentTimeline.layout.items.map(\.text), ["真快<啊"])
        options.blockLevel = 10
        let filtered = try DanmakuTimeline(data: raw, pixels: CGSize(width: 640, height: 360), options: options).layout
        XCTAssertTrue(filtered.items.isEmpty)
        XCTAssertTrue(filtered.hasSourceItems)
        let legacy = try JSONDecoder().decode(DanmakuOptions.self, from: Data(#"{"enabled":true,"stride":1,"opacity":0.5,"size":1.2,"area":50}"#.utf8))
        XCTAssertEqual(legacy.blockLevel, 0)
        XCTAssertEqual(legacy.area, 50)
        XCTAssertEqual(try JSONDecoder().decode(DanmakuOptions.self, from: JSONEncoder().encode(options)), options)
    }

    func testVisibleSamplingPauseAndForwardBackwardSeek() async throws {
        var options = DanmakuOptions()
        options.stride = 1
        let timeline = try DanmakuTimeline(data: xml, pixels: CGSize(width: 640, height: 360), options: options)
        let layout = timeline.layout
        XCTAssertEqual(layout.visibleIndices(at: 0), [])
        XCTAssertEqual(layout.visibleIndices(at: 1), [0])
        XCTAssertEqual(layout.visibleIndices(at: 2), [0, 1])
        XCTAssertEqual(layout.visibleIndices(at: 6), [0])
        XCTAssertEqual(layout.visibleIndices(at: 9), [])
        XCTAssertEqual(layout.visibleIndices(at: 20), [2])
        XCTAssertEqual(layout.visibleIndices(at: 28), [])
        let paused = await timeline.sprites(at: 3)
        let moving = try XCTUnwrap(paused[0])
        let original = moving.origin(at: 3, item: layout.items[0], layout: layout)
        XCTAssertEqual(moving.origin(at: 3, item: layout.items[0], layout: layout), original)
        XCTAssertLessThan(moving.origin(at: 4, item: layout.items[0], layout: layout).x, original.x)
        let forward = await timeline.sprites(at: 21)
        XCTAssertEqual(Array(forward.keys), [2])
        let backward = await timeline.sprites(at: 3)
        XCTAssertEqual(backward[0]?.origin(at: 3, item: layout.items[0], layout: layout), original)
    }
}
