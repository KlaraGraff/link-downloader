import AVFoundation
import XCTest
@testable import LinkDownloader

final class SubtitleTimelineTests: XCTestCase {
    func testParsesSRTAndVTTTimingAndMarkup() {
        let text = """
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

    func testBOMSettingsEntitiesAndOverlappingCues() {
        let data = Data(("\u{feff}00:01.200\t-->\t00:04,000 align:start\r\n<i>A &amp; B</i>\r\n" +
            "&lt;test&gt; &#x41;&#66;\r\n \t\r\n2\r\n00:02,000 --> 00:03.000\r\nNext").utf8)
        let cues = SubtitleTimeline.parse(data)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(SubtitleTimeline.cue(at: 2, in: cues), "A & B\n<test> AB\nNext")
        XCTAssertEqual(SubtitleTimeline.cue(at: 3, in: cues), "A & B\n<test> AB")
        XCTAssertNil(SubtitleTimeline.cue(at: 4, in: cues))
    }

    func testMalformedCuesDoNotDiscardLaterCues() {
        let bad = ["00:99.200", "-1:00:01.000", "NaN:01:00.000", "00:01.000", "00:08.000", "1:2"]
        let blocks = bad.map { "\($0) --> 00:01.000\nInvalid" }
        let source = (blocks + ["01:00:00,000 --> 01:00:03.500\nValid"]).joined(separator: "\n\n")
        XCTAssertEqual(SubtitleTimeline.parse(Data(source.utf8)), [SubtitleCue(start: 3600, end: 3603.5, text: "Valid")])
    }

    @MainActor
    func testPausedSeekTrackSwitchAndPerVideoPersistence() async throws {
        let root = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "subtitle-seek")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let video = root.appendingPathComponent("sample.mp4")
        try await MP4MergerWiringTests.writeSyntheticH264Video(to: video, durationSeconds: 6)
        let target = MediaPlayerTarget(title: "Clip", source: .localFile(video))
        try Data("00:00.000 --> 00:02.000\nFirst\n\n00:02.000 --> 00:04.000\nSecond".utf8)
            .write(to: root.appendingPathComponent("sample.en.srt"))
        try Data("WEBVTT\n\n00:00.000 --> 00:04.000\n切换".utf8)
            .write(to: root.appendingPathComponent("sample.zh.vtt"))
        let controls = SubtitleControls(defaults: defaults)
        await controls.discover(target, directory: root)
        XCTAssertNil(controls.selection)
        let player = AVPlayer(url: video)
        player.isMuted = true
        func seek(_ seconds: Double) async {
            let done = await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                                         toleranceBefore: .zero, toleranceAfter: .zero)
            XCTAssertTrue(done)
            XCTAssertEqual(player.timeControlStatus, .paused)
        }
        func expect(_ text: String?) async throws {
            for _ in 0..<100 where controls.text != text { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(controls.text, text)
        }
        await seek(1)
        controls.selection = "sample.en.srt"
        let english = Task { await controls.display(on: player) }
        defer { english.cancel() }
        try await expect("First")
        await seek(3)
        try await expect("Second")
        english.cancel()
        controls.selection = "sample.zh.vtt"
        let chinese = Task { await controls.display(on: player) }
        defer { chinese.cancel() }
        try await expect("切换")
        await seek(5)
        try await expect(nil)

        let reopened = SubtitleControls(defaults: defaults)
        let other = MediaPlayerTarget(title: "Clip", source: .localFile(root.appendingPathComponent("other.mp4")))
        await reopened.discover(other, directory: root)
        XCTAssertTrue(reopened.tracks.isEmpty)
        XCTAssertNil(reopened.selection)
        await reopened.discover(target, directory: root)
        XCTAssertEqual(reopened.selection, "sample.zh.vtt")
        reopened.selection = nil
        await controls.discover(target, directory: root)
        XCTAssertNil(controls.selection)
    }
}
