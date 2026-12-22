import XCTest

extension XCUIApplication {
    /// A tap on the empty part of the video, away from every control.
    func tapEmptyVideo() {
        coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.35)).tap()
    }

    /// Brings the controls up if they faded, then taps one of them.
    func tapPlayerControl(_ identifier: String) {
        let button = buttons[identifier]
        for _ in 0..<3 {
            if !button.waitForExistence(timeout: 1) { tapEmptyVideo() }
            if button.waitForExistence(timeout: 2), button.isHittable {
                button.tap()
                return
            }
        }
        XCTFail("Player control \(identifier) never appeared")
    }

    func tapPlayerMenu(_ items: String...) {
        tapPlayerControl("mediaPlayer.more")
        for item in items {
            let button = buttons[item].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 5), "Menu item \(item)")
            button.tap()
        }
    }
}

final class GlassPlayerControlsUITests: XCTestCase {
    override func tearDownWithError() throws {
        // Not in a `defer`: those are skipped when a failure stops the test, leaving the next one in landscape.
        XCUIDevice.shared.orientation = .portrait
    }

    func testMenuAndSpeedChoiceOutlastIdleThenHideAndCloseInPortrait() throws {
        continueAfterFailure = false
        guard let sample = ProcessInfo.processInfo.environment["LD_SAMPLE_VIDEO"] else {
            throw XCTSkip("Provide a silent video of at least 60 seconds via TEST_RUNNER_LD_SAMPLE_VIDEO")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-LD_UITEST_ISOLATED", "-LD_UITEST_OPEN_PLAYER", sample,
                               "-AppleLanguages", "(en)"]
        app.launch()
        defer { app.terminate() }
        XCTAssertLessThan(app.frame.width, app.frame.height)
        let more = app.buttons["mediaPlayer.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        app.tapPlayerControl("mediaPlayer.more")
        let speed = app.buttons["Playback speed"]
        XCTAssertTrue(speed.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["danmaku.toggle"].exists, "No comments file, so no comment entries")
        XCTAssertFalse(app.buttons["Subtitles"].exists)
        XCTAssertFalse(app.buttons["Audio"].exists)
        sleep(6)
        XCTAssertTrue(speed.exists, "Menu stays open past the idle time")
        XCTAssertTrue(more.exists, "Controls stay under the open menu")
        speed.tap()
        let fast = app.buttons["mediaPlayer.speed.1.5"]
        XCTAssertTrue(fast.waitForExistence(timeout: 5))
        sleep(6)
        XCTAssertTrue(fast.exists, "Speed choice stays open past the idle time")
        XCTAssertTrue(more.exists)
        capture("speed-choice")
        fast.tap()
        XCTAssertTrue(more.waitForNonExistence(timeout: 8), "The idle timer restarts afterwards")
        app.tapPlayerMenu("Playback speed")
        XCTAssertTrue(app.buttons["mediaPlayer.speed.1.5"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["mediaPlayer.speed.1.5"].isSelected, "Current speed is marked")
        app.buttons["mediaPlayer.speed.1.0"].tap()

        // Scrub while playing: the controls must still fade afterwards.
        let slider = app.sliders["mediaPlayer.progress"]
        XCTAssertTrue(more.waitForNonExistence(timeout: 8))
        app.tapEmptyVideo() // fresh idle time, so the controls cannot fade mid-gesture
        XCTAssertTrue(slider.waitForExistence(timeout: 3))
        slider.adjust(toNormalizedSliderPosition: 0.3)
        XCTAssertTrue(more.waitForNonExistence(timeout: 9))
        capture("portrait-hidden")
        app.tapEmptyVideo()
        XCTAssertTrue(more.waitForExistence(timeout: 3))
        capture("portrait-shown")
        XCTAssertEqual(app.buttons.matching(identifier: "mediaPlayer.close").count, 1)
        app.tapPlayerControl("mediaPlayer.close")
        XCTAssertTrue(app.buttons["下载列表"].waitForExistence(timeout: 8))
    }

    func testLaunchArgumentRestoresSystemControls() {
        let app = XCUIApplication()
        app.launchArguments = ["-LD_UITEST_ISOLATED", "-LD_UITEST_OPEN_PLAYER",
                               NSTemporaryDirectory() + "ld-uitest-player-sample.mp4",
                               "-LD_SYSTEM_PLAYER", "YES"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["mediaPlayer.close"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["mediaPlayer.more"].exists)
    }

    func testLandscapeHideRevealScrubAndDismiss() throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "silent-subtitle", withExtension: "mp4"))
        let sample = ProcessInfo.processInfo.environment["LD_SAMPLE_VIDEO"].map { URL(fileURLWithPath: $0) } ?? bundled
        let video = root.appendingPathComponent("player.mp4")
        try FileManager.default.copyItem(at: sample, to: video)
        let messages = ["前方高能", "好漂亮！", "这个配色好看", "再看一遍", "来了来了", "一路顺风"]
        let rows = (0..<120).map { i in
            "<d p=\"\(Double(i)/4),1,25,16777215\">\(messages[(i/2)%messages.count])</d>"
        }
        try ("<i>" + rows.joined() + "</i>").write(to: root.appendingPathComponent("player.xml"),
                                                    atomically: true, encoding: .utf8)
        let app = XCUIApplication()
        app.launchArguments = ["-LD_UITEST_ISOLATED", "-LD_UITEST_OPEN_PLAYER", video.path]
        app.launch()
        defer { app.terminate() }
        let close = app.buttons["mediaPlayer.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        let play = app.buttons["mediaPlayer.playPause"]
        let slider = app.sliders["mediaPlayer.progress"]
        XCTAssertTrue(play.waitForExistence(timeout: 3))
        XCTAssertTrue(slider.exists)
        XCTAssertEqual(app.buttons.matching(identifier: "mediaPlayer.close").count, 1)
        XCTAssertFalse(app.buttons["danmaku.toggle"].exists)
        capture("glass-shown")
        XCTAssertTrue(close.waitForNonExistence(timeout: 7))
        XCTAssertFalse(play.exists)
        XCTAssertFalse(slider.exists)
        XCTAssertFalse(app.buttons["mediaPlayer.more"].exists)
        capture("glass-hidden")

        app.tapEmptyVideo()
        XCTAssertTrue(play.waitForExistence(timeout: 3))
        play.tap()
        slider.adjust(toNormalizedSliderPosition: 0.7)
        // Wait past idle timeout and the progress refresh, verifying the
        // paused player itself moved, not just the thumb during the drag.
        sleep(4)
        XCTAssertTrue(close.isHittable)
        let elapsed = app.staticTexts["mediaPlayer.elapsed"].label
        let parts = elapsed.split(separator: ":").compactMap { Int($0) }
        XCTAssertGreaterThan(parts.reduce(0) { $0 * 60 + $1 }, 15, elapsed)
        close.tap()
        // On Home only; the button that opens the sidebar does not exist on iPad, where the sidebar always shows.
        XCTAssertTrue(app.buttons["下载列表"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.otherElements["mediaPlayer.video"].exists)
    }

    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
