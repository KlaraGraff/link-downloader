import XCTest

/// iPad layout: permanent sidebar next to the page. The iPhone layout is covered by `NavigationSwipeUITests`.
final class SplitViewNavigationUITests: XCTestCase {
    private static let uiTimeout: TimeInterval = 6
    private static let pages = [
        ("sidebar-tasks", "下载"), ("sidebar-library", "历史记录"), ("sidebar-section-1", "分区记录"),
        ("sidebar-pan", "网盘"), ("sidebar-telegram", "Telegram"),
        ("sidebar-help", "新手帮助")
    ]

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "The split view layout exists only on iPad")
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    func testHomeButtonOpensDownloadsAndBackReturnsHome() {
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            let app = launch(orientation)
            for _ in 0..<2 {
                app.buttons["下载列表"].tap()
                assertStays(on: "下载", in: app)
                app.navigationBars["下载"].buttons["BackButton"].firstMatch.tap()
                assertHome(in: app)
            }
            app.terminate()
        }
    }

    func testEverySidebarRowOpensItsPageAndHomeReturns() {
        let app = launch(.landscapeLeft)
        attachScreenshot(of: app, named: "ipad-sidebar-home")
        for (row, title) in Self.pages {
            tapRow(row, in: app)
            assertStays(on: title, in: app)
            XCTAssertTrue(app.buttons[row].isSelected, "\(row) should be marked as the current page")
            if row == "sidebar-tasks" { attachScreenshot(of: app, named: "ipad-sidebar-downloads") }
        }
        tapRow("sidebar-home", in: app)
        assertHome(in: app)

        // Straight from Home to each page, as well as from page to page above.
        for (row, title) in Self.pages {
            tapRow(row, in: app)
            assertStays(on: title, in: app)
            tapRow("sidebar-home", in: app)
            assertHome(in: app)
        }
    }

    func testSidebarRowOpensPageInPortrait() {
        let app = launch(.portrait)
        tapRow("sidebar-tasks", in: app)
        assertStays(on: "下载", in: app)
    }

    func testRotationAndSidebarToggleKeepThePage() {
        let app = launch(.landscapeLeft)
        tapRow("sidebar-tasks", in: app)
        assertStays(on: "下载", in: app)

        XCUIDevice.shared.orientation = .portrait
        assertStays(on: "下载", in: app)
        XCUIDevice.shared.orientation = .landscapeLeft
        assertStays(on: "下载", in: app)

        showSidebar(in: app)
        sidebarToggle(in: app).tap()
        XCTAssertTrue(waitUntil { !app.buttons["sidebar-pan"].isHittable }, "Sidebar should hide")
        assertStays(on: "下载", in: app)

        tapRow("sidebar-pan", in: app)
        assertStays(on: "网盘", in: app)
    }

    // MARK: - Helpers

    private func launch(_ orientation: UIDeviceOrientation) -> XCUIApplication {
        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchArguments = ["-LD_UITEST_ISOLATED", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        XCTAssertTrue(app.buttons["下载列表"].waitForExistence(timeout: 10), "App should launch onto Home")
        return app
    }

    private func tapRow(_ identifier: String, in app: XCUIApplication) {
        showSidebar(in: app)
        app.buttons[identifier].tap()
    }

    private func showSidebar(in app: XCUIApplication) {
        let home = app.buttons["sidebar-home"]
        if !(home.exists && home.isHittable) {
            sidebarToggle(in: app).tap()
        }
        XCTAssertTrue(waitUntil { home.exists && home.isHittable }, "Sidebar should be visible")
    }

    private func sidebarToggle(in app: XCUIApplication) -> XCUIElement {
        let toggle = app.buttons.matching(NSPredicate(
            format: "identifier == 'ToggleSidebar' OR label IN {'显示边栏', '隐藏边栏', 'Show Sidebar', 'Hide Sidebar'}"
        )).firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: Self.uiTimeout), "Sidebar button should exist")
        return toggle
    }

    /// The old bug opened the page and closed it again at once, so the page must still be there a moment later.
    private func assertStays(on title: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let bar = app.navigationBars[title]
        XCTAssertTrue(bar.waitForExistence(timeout: Self.uiTimeout), "\(title) should open", file: file, line: line)
        XCTAssertFalse(waitUntil(timeout: 1) { !bar.exists }, "\(title) should stay open", file: file, line: line)
    }

    private func assertHome(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.buttons["下载列表"].waitForExistence(timeout: Self.uiTimeout), "Home should show", file: file, line: line)
        for (_, title) in Self.pages {
            XCTAssertTrue(waitUntil { !app.navigationBars[title].exists }, "\(title) should be closed", file: file, line: line)
        }
    }

    private func waitUntil(timeout: TimeInterval = SplitViewNavigationUITests.uiTimeout, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }

    private func attachScreenshot(of app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
