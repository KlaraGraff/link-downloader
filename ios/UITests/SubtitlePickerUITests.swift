import XCTest

final class SubtitlePickerUITests: XCTestCase {
    override func tearDownWithError() throws {
        // Not in a `defer`: those are skipped when a failure stops the test, leaving the next one in landscape.
        XCUIDevice.shared.orientation = .portrait
    }

    func testPickerAndCuePortraitAndLandscape() throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "silent-subtitle", withExtension: "mp4"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("sample.mp4")
        try FileManager.default.copyItem(at: sample, to: video)
        try "WEBVTT\n\n00:00:00.000 --> 00:00:30.000\nFixture subtitle\n".write(
            to: root.appendingPathComponent("sample.en.vtt"), atomically: true, encoding: .utf8)
        let app = XCUIApplication()
        app.launchArguments = ["-LD_UITEST_ISOLATED", "-LD_UITEST_OPEN_PLAYER", video.path, "-AppleLanguages", "(en)"]
        app.launch()
        defer { app.terminate() }
        let more = app.buttons["mediaPlayer.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        // The clip is as long as its single cue (30 s); pause so menu steps cannot outrun it.
        app.tapPlayerControl("mediaPlayer.playPause")
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            app.tapPlayerMenu("Subtitles")
            capture("subtitle-picker-\(orientation.rawValue)")
            let track = app.buttons["subtitle.track.sample.en.vtt"]
            XCTAssertTrue(track.waitForExistence(timeout: 5))
            track.tap()
            let caption = app.staticTexts["subtitle.caption"]
            XCTAssertTrue(caption.waitForExistence(timeout: 5))
            XCTAssertEqual(caption.label, "Fixture subtitle")
            capture("subtitle-cue-\(orientation.rawValue)")
            app.tapPlayerMenu("Subtitles")
            XCTAssertTrue(app.buttons["subtitle.off"].waitForExistence(timeout: 5))
            capture("subtitle-picker-with-cue-\(orientation.rawValue)")
            app.buttons["subtitle.off"].tap()
            XCTAssertFalse(caption.exists)
        }
    }
}
