import XCTest

/// The in-app player must fill the whole window with no navigation bar, in portrait and landscape.
final class MediaPlayerFullScreenUITests: XCTestCase {
    private static let uiTimeout: TimeInterval = 10
    /// Title the `-LD_UITEST_OPEN_PLAYER` hook gives the player (`RootView.openUITestPlayerIfRequested`).
    private static let sampleTitle = "示例已完成视频"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
    }

    func testPlayerFillsScreenInPortrait() {
        let app = launchWithPlayer()
        assertPlayerFillsWindow(in: app, context: "portrait")
    }

    func testPlayerFillsScreenInLandscape() {
        let app = launchWithPlayer()
        XCUIDevice.shared.orientation = .landscapeLeft
        let window = app
        let landscape = NSPredicate { _, _ in window.frame.width > window.frame.height }
        wait(for: [XCTNSPredicateExpectation(predicate: landscape, object: nil)], timeout: Self.uiTimeout)
        assertPlayerFillsWindow(in: app, context: "landscape")
    }

    func testDoneReturnsToApp() {
        let app = launchWithPlayer()
        let video = app.otherElements["mediaPlayer.video"]
        XCTAssertTrue(video.waitForExistence(timeout: Self.uiTimeout))
        let close = app.buttons["mediaPlayer.close"]
        XCTAssertTrue(close.waitForExistence(timeout: Self.uiTimeout), "Player should offer a close button")
        app.tapPlayerControl("mediaPlayer.close")
        // On Home only; the button that opens the sidebar does not exist on iPad, where the sidebar always shows.
        XCTAssertTrue(app.buttons["下载列表"].waitForExistence(timeout: Self.uiTimeout), "Close should return to Home")
        XCTAssertTrue(video.waitForNonExistence(timeout: Self.uiTimeout), "Player should be dismissed")
    }

    func testResumeAfterDismissal() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LD_SAMPLE_VIDEO"] != nil,
                          "Provide a silent sample longer than 15s via TEST_RUNNER_LD_SAMPLE_VIDEO")
        let app = launchWithPlayer()
        defer { app.terminate() }
        let close = app.buttons["mediaPlayer.close"]
        XCTAssertTrue(close.waitForExistence(timeout: Self.uiTimeout))
        sleep(7)
        app.tapPlayerControl("mediaPlayer.close") // controls have faded by now
        XCTAssertTrue(close.waitForNonExistence(timeout: Self.uiTimeout))
        app.terminate()
        app.launch()
        let restart = app.buttons["mediaPlayer.restart"]
        XCTAssertTrue(restart.waitForExistence(timeout: Self.uiTimeout))
        restart.tap()
        XCTAssertTrue(restart.waitForNonExistence(timeout: 2))
    }

    // MARK: - Helpers

    private func launchWithPlayer() -> XCUIApplication {
        let app = XCUIApplication()
        // Optional real clip via TEST_RUNNER_LD_SAMPLE_VIDEO; a missing file still opens the player view.
        let sample = ProcessInfo.processInfo.environment["LD_SAMPLE_VIDEO"]
            ?? NSTemporaryDirectory() + "ld-uitest-player-sample.mp4"
        app.launchArguments = ["-LD_UITEST_ISOLATED", "-LD_UITEST_OPEN_PLAYER", sample]
        app.launch()
        return app
    }

    private func assertPlayerFillsWindow(in app: XCUIApplication, context: String) {
        let video = app.otherElements["mediaPlayer.video"]
        XCTAssertTrue(video.waitForExistence(timeout: Self.uiTimeout), "Player should open (\(context))")
        let window = app.frame
        sleep(2)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "player-\(context)"
        shot.lifetime = .keepAlways
        add(shot)
        let settled = NSPredicate { _, _ in video.frame.equalTo(window) }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)], timeout: 3)
        XCTAssertEqual(result, .completed, "Video view \(video.frame) should equal window \(window) (\(context))")
        XCTAssertFalse(app.navigationBars[Self.sampleTitle].exists, "Player must not show a navigation bar over the video (\(context))")
    }
}
