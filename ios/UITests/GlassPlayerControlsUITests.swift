import XCTest

final class GlassPlayerControlsUITests: XCTestCase {
    override func tearDownWithError() throws {
        // Not in a `defer`: those are skipped when a failure stops the test, leaving the next one in landscape.
        XCUIDevice.shared.orientation = .portrait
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
        app.launchArguments = ["-LD_UITEST_ISOLATED", "-LD_GLASS_PLAYER", "-LD_UITEST_OPEN_PLAYER", video.path]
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

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.35)).tap()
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
