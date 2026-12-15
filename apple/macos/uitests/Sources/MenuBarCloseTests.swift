import XCTest

/// macOS GUI regression tests for the already-installed PySide6 LinkDownloader app
/// (`io.github.linkdownloader.mac`).
///
/// Covers two behaviours not exercised by headless Python unit tests:
/// 1. Closing the main window keeps the app running in the macOS menu bar (`QSystemTrayIcon`),
///    reopening from the menu-bar status item restores the main window, and Cmd-Q terminates.
/// 2. Opening the browser Cookie login window (`Settings` -> `网络与登录` -> `网站登录` -> `登录`,
///    which opens `LoginDialog` and spawns Edge/Chrome/Brave via `browser.open_plain`), closing it,
///    and verifying the main window remains intact.
final class MenuBarCloseTests: XCTestCase {

    private let targetBundleID = "io.github.linkdownloader.mac"

    /// Chromium browsers supported by `apple/macos/adapters/browser.py` (`_MAC_APPS`),
    /// ordered to match `MacBrowserBackend.installed()` priority (Edge -> Chrome -> Brave).
    private let supportedBrowserBundleIDs = [
        "com.microsoft.edgemac",
        "com.google.Chrome",
        "com.brave.Browser",
    ]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testMenuBarCloseReopenCookieWindowAndQuit() throws {
        let app = XCUIApplication(bundleIdentifier: targetBundleID)

        // Ensure a clean starting state if a prior run left the app open.
        if app.state != .notRunning {
            app.terminate()
            _ = app.wait(for: .notRunning, timeout: 10)
        }

        // MARK: Step 1 — Launch the installed app and wait for the main window (30 s timeout)
        let mainWindow: XCUIElement = XCTContext.runActivity(
            named: "Step 1: Launch app and wait for main window"
        ) { activity in
            app.launch()

            let window = self.mainWindow(in: app)
            XCTAssertTrue(
                window.waitForExistence(timeout: 30),
                "Main window did not appear within 30 s (app state: \(app.state.rawValue))"
            )

            // First-run welcome tour (`TourPanel` in `app/help_ui.py`) is scheduled 700 ms after
            // `MainWindow.__init__` when `tour_shown` is false; dismiss it if present so later
            // steps interact with an unobstructed main window.
            let skipTourButton = window.buttons["跳过"].firstMatch
            if skipTourButton.waitForExistence(timeout: 2.5) {
                skipTourButton.click()
                _ = self.waitUntil(timeout: 5) { !skipTourButton.exists }
            }

            self.attachScreenshot(named: "01-launched-main-window", to: activity)
            return window
        }

        // MARK: Step 2 — Close main window; assert app stays running and menu-bar status item exists
        let statusItem: XCUIElement = XCTContext.runActivity(
            named: "Step 2: Close main window and verify menu-bar status item"
        ) { activity in
            let closeButton = mainWindow.buttons[XCUIIdentifierCloseWindow].firstMatch
            XCTAssertTrue(
                closeButton.waitForExistence(timeout: 5),
                "Native macOS close button (XCUIIdentifierCloseWindow) not found on main window"
            )
            closeButton.click()

            let windowHidden = self.waitUntil(timeout: 10) { !mainWindow.exists }
            XCTAssertTrue(
                windowHidden,
                "Main window remained visible after clicking the close button"
            )

            let stateAfterClose = app.state
            XCTAssertTrue(
                stateAfterClose == .runningForeground || stateAfterClose == .runningBackground,
                "App should keep running after closing main window (got state \(stateAfterClose.rawValue))"
            )

            let item = self.findStatusItem(in: app, timeout: 10)
            XCTAssertTrue(
                item.exists,
                "Qt QSystemTrayIcon status item was not found in app.statusItems"
            )

            self.attachScreenshot(named: "02-closed-to-menubar", to: activity)
            return item
        }

        // MARK: Step 3 — Reopen main window from the menu-bar item
        XCTContext.runActivity(named: "Step 3: Reopen main window from menu-bar item") { activity in
            statusItem.click()

            // Real QMenu action title from `app/gui.py:_setup_tray`:
            // `show = QAction('显示主窗口', self)`
            let showMenuItem = self.findMenuItem(named: "显示主窗口", in: app, statusItem: statusItem)
            if showMenuItem.waitForExistence(timeout: 5) {
                self.attachScreenshot(named: "03a-menubar-menu-open", to: activity)
                showMenuItem.click()
            } else if !self.mainWindow(in: app).exists {
                XCTFail(
                    "Menu-bar action '显示主窗口' did not appear after clicking status item, " +
                    "and main window did not reopen automatically"
                )
            }

            let reopenedWindow = self.mainWindow(in: app)
            XCTAssertTrue(
                reopenedWindow.waitForExistence(timeout: 15),
                "Main window did not reappear after choosing '显示主窗口'"
            )

            self.attachScreenshot(named: "03b-reopened-main-window", to: activity)
        }

        // MARK: Step 4 — Open browser Cookie login window, close it, assert main window remains
        XCTContext.runActivity(
            named: "Step 4: Open and close browser Cookie login window"
        ) { activity in
            if app.state != .runningForeground {
                app.activate()
            }

            let activeMainWindow = self.mainWindow(in: app)
            XCTAssertTrue(activeMainWindow.waitForExistence(timeout: 5))

            // Open `SettingsPanel` (`app/gui.py:1012`: QShortcut('Ctrl+,') -> Cmd+, on macOS).
            app.typeKey(",", modifierFlags: .command)

            // Navigate to the `网络与登录` settings page (`app/settings_dialog.py:24`).
            // `NavItem` is a checkable `QAbstractButton` subclass, so match `.any` descendant
            // to be resilient across Qt AX role mappings (AXButton / AXCheckBox).
            let networkNav = activeMainWindow.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@ OR title == %@", "网络与登录", "网络与登录"))
                .firstMatch
            XCTAssertTrue(
                networkNav.waitForExistence(timeout: 10),
                "Settings panel did not open or '网络与登录' tab was not found after pressing Cmd+,"
            )
            networkNav.click()

            // Wait for the `网站登录` section (`app/settings_dialog.py:564`) and locate the first
            // site's login button (`YouTube` row in `site_login.COMMON`).
            let siteLoginHeader = activeMainWindow.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@ OR title == %@", "网站登录", "网站登录"))
                .firstMatch
            XCTAssertTrue(
                siteLoginHeader.waitForExistence(timeout: 8),
                "'网站登录' section did not appear on the '网络与登录' page"
            )

            guard let loginButton = self.findFirstSiteLoginButton(
                in: activeMainWindow,
                below: siteLoginHeader
            ) else {
                XCTFail("Could not locate a '登录' / '重新登录' button under '网站登录'")
                return
            }

            XCTAssertTrue(
                loginButton.isEnabled,
                "Site login button is disabled — install Microsoft Edge, Google Chrome, or Brave " +
                "Browser in the VM so `app/browser.py` can open the browser Cookie login window"
            )

            // Record baseline window counts for supported Chromium browsers before clicking login.
            let baselineWindows = self.browserWindowCounts()

            loginButton.click()

            // `LoginDialog` (`app/login_ui.py`) is an in-window `ui.Dialog` overlay with
            // `取消` and `完成` buttons; in parallel it spawns Edge/Chrome/Brave via
            // `browser.open_plain(site.url, browser)`.
            let cancelDialogButton = activeMainWindow.buttons["取消"].firstMatch
            XCTAssertTrue(
                cancelDialogButton.waitForExistence(timeout: 10),
                "In-window LoginDialog ('取消' button) did not appear after clicking '登录'"
            )

            guard let spawned = self.waitForNewBrowserWindow(
                baseline: baselineWindows,
                timeout: 20
            ) else {
                self.attachScreenshot(named: "04a-browser-cookie-window-missing", to: activity)
                XCTFail(
                    "Browser Cookie login window (Edge / Chrome / Brave) did not appear within 20 s"
                )
                return
            }

            let browserApp = spawned.app
            let browserWindow = browserApp.windows.firstMatch
            XCTAssertTrue(browserWindow.exists, "Spawned browser window should exist")
            self.attachScreenshot(named: "04a-browser-cookie-window-open", to: activity)

            // Close the browser Cookie window via its native close button (fallback: Cmd+W).
            let browserCloseButton = browserWindow.buttons[XCUIIdentifierCloseWindow].firstMatch
            if browserCloseButton.exists && browserCloseButton.isHittable {
                browserCloseButton.click()
            } else {
                browserApp.activate()
                browserApp.typeKey("w", modifierFlags: .command)
            }

            let baselineForBrowser = baselineWindows[spawned.bundleID] ?? 0
            let browserWindowClosed = self.waitUntil(timeout: 10) {
                browserApp.state == .notRunning || browserApp.windows.count <= baselineForBrowser
            }
            XCTAssertTrue(
                browserWindowClosed,
                "Browser Cookie window did not close within 10 s"
            )

            // Return to LinkDownloader and dismiss `LoginDialog` (or the post-close
            // '没有检测到 … 的登录' `ui.alert` if the poll already completed) plus `SettingsPanel`.
            app.activate()
            self.dismissLoginDialogAndSettings(in: app, mainWindow: activeMainWindow)

            XCTAssertTrue(
                browserApp.state == .notRunning || browserApp.windows.count <= baselineForBrowser,
                "Browser Cookie window should remain closed"
            )
            XCTAssertTrue(
                activeMainWindow.exists,
                "Main window should remain open after closing the browser Cookie window"
            )

            self.attachScreenshot(named: "04b-browser-cookie-window-closed", to: activity)
        }

        // MARK: Step 5 — Press Cmd-Q and assert the app terminates within 15 s
        XCTContext.runActivity(named: "Step 5: Press Cmd-Q and assert termination") { activity in
            if app.state != .runningForeground {
                app.activate()
            }

            app.typeKey("q", modifierFlags: .command)

            let terminated = app.wait(for: .notRunning, timeout: 15)
            self.attachScreenshot(named: "05-after-cmd-q", to: activity)
            XCTAssertTrue(
                terminated,
                "App did not terminate within 15 s after Cmd-Q (state: \(app.state.rawValue))"
            )
        }
    }

    // MARK: - Helpers

    private func mainWindow(in app: XCUIApplication) -> XCUIElement {
        let titled = app.windows.matching(
            NSPredicate(format: "title IN %@", ["链接解析下载器", "LinkDownloader"])
        ).firstMatch
        return titled.exists ? titled : app.windows.firstMatch
    }

    /// Qt 6 (`QCocoaSystemTrayIcon`) creates an `NSStatusItem` inside the app's own process,
    /// which macOS Accessibility exposes under `AXExtrasMenuBar` (`app.statusItems`), not under
    /// `com.apple.systemuiserver` or `com.apple.controlcenter`.
    private func findStatusItem(in app: XCUIApplication, timeout: TimeInterval) -> XCUIElement {
        let named = app.statusItems.matching(
            NSPredicate(
                format: "label CONTAINS %@ OR title CONTAINS %@ OR label CONTAINS %@ OR title CONTAINS %@",
                "链接解析下载器", "链接解析下载器", "LinkDownloader", "LinkDownloader"
            )
        ).firstMatch
        let first = app.statusItems.firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if named.exists {
                return named
            }
            if first.exists {
                return first
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return named.exists ? named : first
    }

    private func findMenuItem(
        named title: String,
        in app: XCUIApplication,
        statusItem: XCUIElement
    ) -> XCUIElement {
        let scoped = statusItem.menuItems[title].firstMatch
        if scoped.exists {
            return scoped
        }
        return app.menuItems[title].firstMatch
    }

    private func findFirstSiteLoginButton(
        in window: XCUIElement,
        below header: XCUIElement
    ) -> XCUIElement? {
        let candidates = window.buttons.matching(
            NSPredicate(format: "label IN %@ OR title IN %@", ["登录", "重新登录"], ["登录", "重新登录"])
        )
        guard candidates.firstMatch.waitForExistence(timeout: 5) else {
            return nil
        }

        let headerY = header.exists ? header.frame.minY : 0
        let all = candidates.allElementsBoundByIndex
        let belowHeader = all
            .filter { $0.exists && $0.frame.minY >= headerY - 4 }
            .sorted { $0.frame.minY < $1.frame.minY }

        return belowHeader.first ?? candidates.firstMatch
    }

    private func browserWindowCounts() -> [String: Int] {
        var counts: [String: Int] = [:]
        for id in supportedBrowserBundleIDs {
            let browser = XCUIApplication(bundleIdentifier: id)
            let running = browser.state == .runningForeground || browser.state == .runningBackground
            counts[id] = running ? browser.windows.count : 0
        }
        return counts
    }

    private func waitForNewBrowserWindow(
        baseline: [String: Int],
        timeout: TimeInterval
    ) -> (bundleID: String, app: XCUIApplication)? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            for id in supportedBrowserBundleIDs {
                let browser = XCUIApplication(bundleIdentifier: id)
                if browser.state == .runningForeground || browser.state == .runningBackground {
                    let prior = baseline[id] ?? 0
                    if browser.windows.count > prior && browser.windows.firstMatch.exists {
                        return (id, browser)
                    }
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        return nil
    }

    private func dismissLoginDialogAndSettings(
        in app: XCUIApplication,
        mainWindow: XCUIElement
    ) {
        let cancelBtn = mainWindow.buttons["取消"].firstMatch
        if cancelBtn.exists && cancelBtn.isEnabled {
            cancelBtn.click()
        }

        // If `LoginDialog` detected the closed browser window before we clicked `取消`,
        // it runs `browser.read_cookies()` and shows `ui.alert(..., ok='知道了')`.
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let ackBtn = mainWindow.buttons["知道了"].firstMatch
            if ackBtn.exists && ackBtn.isHittable {
                ackBtn.click()
            }
            let stillInLoginDialog = mainWindow.buttons["取消"].firstMatch.exists
                || mainWindow.buttons["完成"].firstMatch.exists
            if !stillInLoginDialog && !ackBtn.exists {
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }

        // Close `SettingsPanel` via Escape (handled by `Overlay.keyPressEvent` in `app/ui.py:1762`).
        let networkNav = mainWindow.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR title == %@", "网络与登录", "网络与登录"))
            .firstMatch
        if networkNav.exists {
            app.typeKey(.escape, modifierFlags: [])
            _ = waitUntil(timeout: 5) { !networkNav.exists }
        }
    }

    private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }

    private func attachScreenshot(named name: String, to activity: XCTActivity) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        activity.add(attachment)
    }
}
