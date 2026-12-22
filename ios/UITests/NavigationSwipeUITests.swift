import XCTest

final class NavigationSwipeUITests: XCTestCase {
    private static let uiTimeout: TimeInterval = 6

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testDownloadsUncertainPhotosChoices() {
        for choice in ["已在相册里", "重新保存"] {
            let app = XCUIApplication()
            app.launchArguments = ["-LD_UITEST_ISOLATED", "-LD_UITEST_UNCERTAIN_PHOTOS", "-AppleLanguages", "(zh-Hans)"]
            app.launch()
            let downloads = app.buttons["下载列表"]
            XCTAssertTrue(downloads.waitForExistence(timeout: 10))
            downloads.tap()
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: Self.uiTimeout))
            XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "相册测试")).firstMatch.exists)
            XCTAssertTrue(alert.buttons["已在相册里"].exists)
            XCTAssertTrue(alert.buttons["重新保存"].exists)
            if choice == "已在相册里" {
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "uncertain-photos-save-alert"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            alert.buttons[choice].tap()
            let status = choice == "已在相册里" ? "已完成 · 已保存到 系统相册" : "排队"
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", status))
                .firstMatch.waitForExistence(timeout: Self.uiTimeout))
            XCTAssertFalse(alert.exists)
            app.terminate()
        }
    }

    // MARK: - 1. Home -> Downloads -> left-edge swipe returns Home without opening sidebar (N1)

    func testHomeToDownloadsLeftEdgeSwipeReturnsHomeWithoutOpeningSidebar() throws {
        let app = try launchIsolatedApp()

        openDownloads(in: app)
        leftEdgeSwipeRight(in: app)

        assertOnHomeRootWithSidebarClosed(in: app, context: "after left-edge back swipe from Downloads")
    }

    // MARK: - 2. Home -> Downloads toolbar back button matches left-edge swipe (N1)

    func testHomeToDownloadsToolbarBackAndSwipeMatch() throws {
        let app = try launchIsolatedApp()

        // Path A: Toolbar native Back button
        openDownloads(in: app)
        let backButton = app.navigationBars["下载"].buttons.element(boundBy: 0)
        XCTAssertTrue(backButton.waitForExistence(timeout: Self.uiTimeout), "Downloads should display native Back button")
        XCTAssertNotEqual(backButton.label, "打开侧边栏", "Pushed Downloads should show Back button instead of drawer toggle")
        backButton.tap()
        assertOnHomeRootWithSidebarClosed(in: app, context: "after tapping native Back button from Downloads")

        // Path B: Left-edge interactive pop swipe
        openDownloads(in: app)
        leftEdgeSwipeRight(in: app)
        assertOnHomeRootWithSidebarClosed(in: app, context: "after left-edge swipe back from Downloads")
    }

    // MARK: - 3. Downloads right-to-left swipe never opens sidebar or Settings (N1 / D2)

    func testDownloadsRightToLeftSwipeNeverOpensSidebarOrSettings() throws {
        let app = try launchIsolatedApp()

        openDownloads(in: app)

        // Swipe right-to-left in empty lower region of the Downloads list
        swipe(in: app, from: CGVector(dx: 0.92, dy: 0.78), to: CGVector(dx: 0.12, dy: 0.78))

        XCTAssertTrue(app.navigationBars["下载"].waitForExistence(timeout: Self.uiTimeout), "RTL swipe must keep user on Downloads")
        assertSidebarClosed(in: app, context: "after RTL swipe on Downloads")
        XCTAssertFalse(app.navigationBars["设置"].exists, "RTL swipe must never open Settings sheet")
    }

    // MARK: - 4. Settings sheet nested subscreens back-swipe pops 1 level without opening sidebar (N2 / D2)

    func testSettingsSheetNestedSubscreensBackSwipePopsOneLevelWithoutOpeningSidebar() throws {
        let app = try launchIsolatedApp()

        // Open Settings sheet from sidebar
        openSidebarViaButton(in: app)
        let settingsRow = app.buttons["设置"]
        XCTAssertTrue(settingsRow.waitForExistence(timeout: Self.uiTimeout), "Sidebar should list Settings")
        settingsRow.tap()

        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: Self.uiTimeout), "Settings sheet should open")
        XCTAssertTrue(app.navigationBars["设置"].buttons["完成"].exists, "Settings sheet should expose dismiss button")
        assertSidebarClosed(in: app, context: "when Settings sheet opens")

        // Push depth 1: LicensesView
        let licensesLink = scrollToElement(app.buttons["开源许可与非官方声明"], in: app)
        XCTAssertTrue(licensesLink.waitForExistence(timeout: Self.uiTimeout), "Licenses link should exist in Settings")
        licensesLink.tap()
        XCTAssertTrue(app.navigationBars["开源许可与声明"].waitForExistence(timeout: Self.uiTimeout), "Licenses screen should push inside Settings sheet")

        // Push depth 2: TermsDisclaimerView
        let termsLink = scrollToElement(app.buttons["完整的使用条款与免责声明"], in: app)
        XCTAssertTrue(termsLink.waitForExistence(timeout: Self.uiTimeout), "Full terms link should exist in Licenses")
        termsLink.tap()
        XCTAssertTrue(app.navigationBars["使用条款与免责声明"].waitForExistence(timeout: Self.uiTimeout), "Terms screen should push at depth 2")

        // First left-edge swipe pops exactly 1 level: Terms -> Licenses
        leftEdgeSwipeRight(in: app)
        XCTAssertTrue(app.navigationBars["开源许可与声明"].waitForExistence(timeout: Self.uiTimeout), "First back swipe should pop exactly one level to Licenses")
        XCTAssertFalse(app.navigationBars["使用条款与免责声明"].exists)
        assertSidebarClosed(in: app, context: "after popping Terms inside Settings sheet")

        // Second left-edge swipe pops exactly 1 level: Licenses -> Settings sheet root
        leftEdgeSwipeRight(in: app)
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: Self.uiTimeout), "Second back swipe should pop to Settings sheet root")
        XCTAssertFalse(app.navigationBars["开源许可与声明"].exists)
        assertSidebarClosed(in: app, context: "after popping Licenses inside Settings sheet")

        // Dismiss Settings sheet cleanly back to Home
        app.navigationBars["设置"].buttons["完成"].tap()
        assertOnHomeRootWithSidebarClosed(in: app, context: "after dismissing Settings sheet")
    }

    // MARK: - 5. Telegram channel back-swipe pops without opening sidebar (N2 / N6 / N15)

    func testTelegramChannelBackSwipePopsWithoutOpeningSidebar() throws {
        let app = try launchIsolatedApp()

        openSidebarViaButton(in: app)
        let telegramRow = app.buttons["Telegram"]
        XCTAssertTrue(telegramRow.waitForExistence(timeout: Self.uiTimeout), "Sidebar should list Telegram")
        telegramRow.tap()

        XCTAssertTrue(app.navigationBars["Telegram"].waitForExistence(timeout: Self.uiTimeout), "Telegram screen should push")
        assertSidebarClosed(in: app, context: "after navigating to Telegram")

        let savedDialog = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "收藏夹")).firstMatch
        XCTAssertTrue(savedDialog.waitForExistence(timeout: Self.uiTimeout), "Seeded Telegram dialog '收藏夹' should appear")
        savedDialog.tap()

        let channelNavBar = app.navigationBars["示例 Telegram 频道"]
        let fallbackNavBar = app.navigationBars["收藏夹"]
        XCTAssertTrue(
            channelNavBar.waitForExistence(timeout: Self.uiTimeout) || fallbackNavBar.exists,
            "Tapping dialog should push Telegram channel screen"
        )

        // First back swipe pops Channel -> Telegram list (not Home, not sidebar)
        leftEdgeSwipeRight(in: app)
        XCTAssertTrue(app.navigationBars["Telegram"].waitForExistence(timeout: Self.uiTimeout), "Back swipe from channel should pop to Telegram list")
        assertSidebarClosed(in: app, context: "after popping Telegram channel")

        // Second back swipe pops Telegram list -> Home root (not sidebar)
        leftEdgeSwipeRight(in: app)
        assertOnHomeRootWithSidebarClosed(in: app, context: "after popping Telegram list to Home")
    }

    // MARK: - 6. Home root left-edge swipe opens sidebar and hides offscreen accessibility (N7 / N8)

    func testHomeRootLeftEdgeSwipeOpensSidebarAndHidesOffscreenAccessibility() throws {
        let app = try launchIsolatedApp()

        // Closed state: offscreen sidebar controls must be hidden from accessibility tree
        XCTAssertTrue(app.buttons["打开侧边栏"].isHittable)
        XCTAssertTrue(app.buttons["更多操作"].exists)
        XCTAssertFalse(app.buttons["关闭侧边栏"].exists, "Closed sidebar scrim must be hidden from accessibility")
        XCTAssertFalse(app.buttons["解析新链接"].exists, "Closed sidebar content must be hidden from accessibility")

        // Open sidebar via strict <=20pt leading edge swipe on Home root
        leftEdgeSwipeRight(in: app)

        let closeScrim = app.buttons["关闭侧边栏"]
        XCTAssertTrue(closeScrim.waitForExistence(timeout: Self.uiTimeout), "Left-edge swipe on Home root should open sidebar")
        XCTAssertTrue(app.buttons["解析新链接"].waitForExistence(timeout: Self.uiTimeout), "Sidebar footer CTA should be accessible when open")
        XCTAssertFalse(app.buttons["更多操作"].exists, "Underlying Home content controls must be accessibility-hidden while sidebar is open")
        XCTAssertFalse(app.buttons["下载选项"].exists, "Underlying Home content controls must be accessibility-hidden while sidebar is open")
        XCTAssertFalse(app.buttons["打开侧边栏"].isHittable, "Underlying Home navigation bar menu button must not be hittable while sidebar is open")
        XCTAssertFalse(app.buttons["下载列表"].isHittable, "Underlying Home navigation bar downloads button must not be hittable while sidebar is open")

        // Tap exposed right scrim strip (outside 86%-wide drawer) to close sidebar and verify accessibility reverses cleanly
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.50)).tap()
        XCTAssertTrue(app.buttons["更多操作"].waitForExistence(timeout: Self.uiTimeout), "Home content controls should return to accessibility tree after closing sidebar")
        assertOnHomeRootWithSidebarClosed(in: app, context: "after closing sidebar via scrim")
    }

    // MARK: - 7. Downloads leading swipe shows button only (no auto-fire) and never fires on back swipe (N4 / D3)

    func testDownloadsLeadingSwipeDoesNotAutoFireOnBackSwipe() throws {
        let app = try launchIsolatedApp()

        openDownloads(in: app)

        let taskTitle = app.staticTexts["示例 1080P 视频"]
        XCTAssertTrue(taskTitle.waitForExistence(timeout: Self.uiTimeout), "Seeded running fixture task should appear in Downloads")
        XCTAssertTrue(app.buttons["暂停下载"].waitForExistence(timeout: Self.uiTimeout), "Seeded task should start in running state")
        XCTAssertFalse(app.staticTexts["已暂停"].exists)

        let rowMidY = normalizedY(for: taskTitle, in: app)

        // A. Left-edge right swipe across the exact task row Y must never auto-fire Pause or open sidebar
        //    (UIKit either pops to Home or reveals the leading '暂停' button without executing it).
        leftEdgeSwipeRight(in: app, dy: rowMidY)
        assertSidebarClosed(in: app, context: "after left-edge swipe across task row")
        if app.buttons["打开侧边栏"].exists {
            // Popped to Home: re-enter Downloads and confirm task is still running
            openDownloads(in: app)
        }
        XCTAssertTrue(taskTitle.waitForExistence(timeout: Self.uiTimeout))
        XCTAssertTrue(app.buttons["暂停下载"].waitForExistence(timeout: Self.uiTimeout), "Back swipe across task row must never auto-fire Pause")
        XCTAssertFalse(app.staticTexts["已暂停"].exists, "Back swipe across task row must never transition task to Paused")

        // B. Explicit in-row leading swipe (outside <=20pt screen edge) must reveal '暂停' button only (allowsFullSwipe: false)
        let refreshedRowMidY = normalizedY(for: taskTitle, in: app)
        swipe(in: app, from: CGVector(dx: 0.16, dy: refreshedRowMidY), to: CGVector(dx: 0.86, dy: refreshedRowMidY))
        XCTAssertTrue(app.buttons["暂停"].waitForExistence(timeout: Self.uiTimeout), "Leading swipe on task row should reveal Pause button")
        XCTAssertTrue(app.buttons["暂停下载"].exists, "Full leading swipe must NOT auto-fire Pause when allowsFullSwipe is false")
        XCTAssertFalse(app.staticTexts["已暂停"].exists, "Full leading swipe must NOT auto-fire Pause when allowsFullSwipe is false")
        assertSidebarClosed(in: app, context: "after in-row leading swipe on Downloads")
    }

    // MARK: - 8. Login and WebLoginSheet swipes stay isolated from sidebar (N12)

    func testLoginAndWebLoginSheetSwipeStaysIsolatedFromSidebar() throws {
        let app = try launchIsolatedApp()

        // Open LoginView sheet from Home '+' menu
        let moreButton = app.buttons["更多操作"]
        XCTAssertTrue(moreButton.waitForExistence(timeout: Self.uiTimeout), "Home composer '+' menu should exist")
        moreButton.tap()

        let loginMenuItem = app.buttons["网站登录信息"]
        XCTAssertTrue(loginMenuItem.waitForExistence(timeout: Self.uiTimeout), "'网站登录信息' menu item should exist")
        loginMenuItem.tap()

        XCTAssertTrue(app.navigationBars["网站登录与 Cookie"].waitForExistence(timeout: Self.uiTimeout), "Login sheet should present")
        assertSidebarClosed(in: app, context: "when Login sheet opens")

        // Left-edge swipe on LoginView sheet must stay isolated from underlying sidebar
        leftEdgeSwipeRight(in: app, dy: 0.55)
        XCTAssertTrue(app.navigationBars["网站登录与 Cookie"].exists, "Login sheet should stay presented after edge swipe")
        assertSidebarClosed(in: app, context: "after left-edge swipe on Login sheet")

        // Open WebLoginSheet from LoginView
        let webLoginButton = app.buttons["网页 / 短信登录 B站"]
        XCTAssertTrue(webLoginButton.waitForExistence(timeout: Self.uiTimeout), "Bilibili web login button should exist")
        webLoginButton.tap()

        let webNavBar = app.navigationBars["登录 B站"]
        XCTAssertTrue(webNavBar.waitForExistence(timeout: Self.uiTimeout), "WebLoginSheet should present over LoginView")
        XCTAssertTrue(app.webViews.staticTexts["Offline login fixture"].waitForExistence(timeout: Self.uiTimeout))
        assertSidebarClosed(in: app, context: "when WebLoginSheet opens")

        // Left-edge swipe inside WebLoginSheet must never leak through to SidebarContainer
        leftEdgeSwipeRight(in: app, dy: 0.55)
        XCTAssertTrue(webNavBar.exists, "WebLoginSheet should stay presented after edge swipe")
        assertSidebarClosed(in: app, context: "after left-edge swipe inside WebLoginSheet")

        // Dismiss WebLoginSheet and LoginView cleanly back to Home
        webNavBar.buttons["取消"].tap()
        XCTAssertTrue(app.navigationBars["网站登录与 Cookie"].waitForExistence(timeout: Self.uiTimeout))
        app.navigationBars["网站登录与 Cookie"].buttons["关闭"].tap()
        assertOnHomeRootWithSidebarClosed(in: app, context: "after dismissing Login sheet")
    }

    // MARK: - Helpers

    private func launchIsolatedApp() throws -> XCUIApplication {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad,
                      "These tests start from the slide-out sidebar layout; iPad shows a permanent sidebar instead")
        let app = XCUIApplication()
        app.launchArguments = ["-LD_UITEST_ISOLATED"]
        app.launch()
        XCTAssertTrue(app.buttons["打开侧边栏"].waitForExistence(timeout: 10), "App should launch onto Home root")
        XCTAssertTrue(app.buttons["下载列表"].exists, "Home toolbar should show Downloads button")
        return app
    }

    private func openDownloads(in app: XCUIApplication) {
        let downloadsButton = app.buttons["下载列表"]
        XCTAssertTrue(downloadsButton.waitForExistence(timeout: Self.uiTimeout))
        downloadsButton.tap()
        XCTAssertTrue(app.navigationBars["下载"].waitForExistence(timeout: Self.uiTimeout), "Downloads screen should push")
    }

    private func openSidebarViaButton(in app: XCUIApplication) {
        let menuButton = app.buttons["打开侧边栏"]
        XCTAssertTrue(menuButton.waitForExistence(timeout: Self.uiTimeout))
        menuButton.tap()
        XCTAssertTrue(app.buttons["关闭侧边栏"].waitForExistence(timeout: Self.uiTimeout), "Sidebar drawer should open")
    }

    private func leftEdgeSwipeRight(in app: XCUIApplication, dy: CGFloat = 0.50) {
        swipe(in: app, from: CGVector(dx: 0.015, dy: dy), to: CGVector(dx: 0.80, dy: dy))
    }

    private func swipe(in app: XCUIApplication, from start: CGVector, to end: CGVector) {
        let startCoord = app.coordinate(withNormalizedOffset: start)
        let endCoord = app.coordinate(withNormalizedOffset: end)
        startCoord.press(forDuration: 0.05, thenDragTo: endCoord)
    }

    private func normalizedY(for element: XCUIElement, in app: XCUIApplication) -> CGFloat {
        let appHeight = max(app.frame.height, 1)
        return min(max(element.frame.midY / appHeight, 0.20), 0.85)
    }

    private func scrollToElement(_ element: XCUIElement, in app: XCUIApplication, maxSwipes: Int = 6) -> XCUIElement {
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable {
                return element
            }
            app.swipeUp()
        }
        return element
    }

    private func assertSidebarClosed(in app: XCUIApplication, context: String) {
        XCTAssertFalse(app.buttons["关闭侧边栏"].exists, "Sidebar scrim must not exist \(context)")
        XCTAssertFalse(app.buttons["解析新链接"].exists, "Sidebar offscreen controls must not exist \(context)")
    }

    private func assertOnHomeRootWithSidebarClosed(in app: XCUIApplication, context: String) {
        XCTAssertTrue(app.buttons["打开侧边栏"].waitForExistence(timeout: Self.uiTimeout), "Home menu button should be visible \(context)")
        XCTAssertTrue(app.buttons["打开侧边栏"].isHittable, "Home menu button should be hittable \(context)")
        XCTAssertTrue(app.buttons["下载列表"].exists, "Home downloads button should be visible \(context)")
        XCTAssertFalse(app.navigationBars["下载"].exists, "Downloads nav bar should be gone \(context)")
        assertSidebarClosed(in: app, context: context)
    }
}
