import XCTest

/// Temporary probe, not for commit: which ways to open Downloads work on iPad?
final class NavigationProbeUITests: XCTestCase {
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-LD_UITEST_ISOLATED"] + extra
        app.launch()
        XCTAssertTrue(app.buttons["下载列表"].waitForExistence(timeout: 10))
        return app
    }

    private func report(_ app: XCUIApplication, _ step: String) {
        for second in 0..<4 {
            print("LDPROBE \(step) t=\(second) downloads=\(app.navigationBars["下载"].exists) alert=\(app.alerts.count)")
            sleep(1)
        }
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = step
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testA_HomeButtonAtOnceThenAgain() {
        let app = launch()
        app.buttons["下载列表"].tap()
        report(app, "A1-first-tap")
        if app.buttons["下载列表"].exists { app.buttons["下载列表"].tap() }
        report(app, "A2-second-tap")
    }

    func testB_HomeButtonAfterSettling() {
        let app = launch()
        sleep(6)
        app.buttons["下载列表"].tap()
        report(app, "B-settled-tap")
    }

    func testC_HomeButtonWithUncertainPhotos() {
        let app = launch(["-LD_UITEST_UNCERTAIN_PHOTOS"])
        sleep(6)
        app.buttons["下载列表"].tap()
        report(app, "C-uncertain")
    }

    func testD_SidebarRow() {
        let app = launch()
        let show = app.buttons["显示边栏"].exists ? app.buttons["显示边栏"] : app.buttons["Show Sidebar"]
        if show.exists { show.tap(); sleep(2) }
        let row = app.collectionViews.staticTexts["下载"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        report(app, "D-sidebar-row")
    }

    func testE_HomeButtonInLandscape() {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch()
        sleep(3)
        app.buttons["下载列表"].tap()
        report(app, "E-landscape")
        XCUIDevice.shared.orientation = .portrait
    }
}
