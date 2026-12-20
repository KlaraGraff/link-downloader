import XCTest
@testable import LinkDownloader

final class SubtitleTimelineTests: XCTestCase {
    func testParsesSRTAndVTTTimingAndMarkup() {
        let text = """\
        WEBVTT

        cue-1
        00:00:01.200 --> 00:00:03.500
        <b>Hello</b> world

        00:00:04,000 --> 00:00:05,000
        第二句
        """
        let cues = SubtitleTimeline.parse(Data(text.utf8))
        XCTAssertEqual(cues, [SubtitleCue(start: 1.2, end: 3.5, text: "Hello world"),
                              SubtitleCue(start: 4, end: 5, text: "第二句")])
        XCTAssertEqual(SubtitleTimeline.cue(at: 2, in: cues), "Hello world")
        XCTAssertNil(SubtitleTimeline.cue(at: 3.5, in: cues))
    }

    func testFindsOnlyMatchingLocalSubtitleTracks() throws {
        let root = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "subtitle")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("WEBVTT".utf8).write(to: root.appendingPathComponent("clip [1080p].zh-Hans.vtt"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("clip [1080p].danmaku.xml"))
        let tracks = SubtitleTrack.find(directory: root, baseName: "clip [1080p]")
        XCTAssertEqual(tracks.map(\.language), ["zh-Hans"])
    }
}
