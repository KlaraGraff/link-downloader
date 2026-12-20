import XCTest

/// macOS GUI regression tests for the already-installed PySide6 LinkDownloader app
/// (`io.github.linkdownloader.mac`).
///
/// Split into two independent tests so Cmd-Q termination is always verified even on VMs
/// without Edge, Chrome, or Brave installed:
/// 1. `testCloseToMenuBarReopenAndQuit` — launch, close to menu bar (`QSystemTrayIcon`),
///    reopen via `显示主窗口`, and terminate via Cmd-Q.
/// 2. `testCookieLoginWindow` — open Settings -> `网络与登录`, verify the site login button
///    from the real Qt AX tree (skipping before launch if no supported browser
///    is installed), and terminate via Cmd-Q.
final class MenuBarCloseTests: GuestAppTestCase {

    /// Chromium browsers supported by `apple/macos/adapters/browser.py` (`_MAC_APPS`),
    /// ordered to match `MacBrowserBackend.installed()` priority (Edge -> Chrome -> Brave).
    private let supportedBrowserBundleIDs = [
        "com.microsoft.edgemac",
        "com.google.Chrome",
        "com.brave.Browser",
    ]

    /// Supported browsers actually installed on this machine. Never create an
    /// `XCUIApplication(bundleIdentifier:)` for a browser that is not installed: XCTest raises
    /// an uncatchable NSInternalInconsistencyException ("The app representing ... could not be found").
    private var installedBrowserBundleIDs: [String] {
        supportedBrowserBundleIDs.filter {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        }
    }

    // Real Qt Accessibility identifiers observed in the VM `R.xcresult` AX snapshot.
    private let settingsNavIdentifier =
        "QApplication.MainWindow.central.SettingsPanel.Card.clear.NavItem"
    private let settingsStackIdentifier =
        "QApplication.MainWindow.central.SettingsPanel.Card.QStackedWidget"
    private let settingsCloseButtonIdentifier =
        "QApplication.MainWindow.central.SettingsPanel.Card.IconButton"

    // MARK: - Test 1: Launch -> Close to menu bar -> Reopen -> Cmd-Q

    func testCloseToMenuBarReopenAndQuit() throws {
        let app = try XCTUnwrap(self.app)
        let mainWindow = try launchAppAndWaitForMainWindow(app, screenshotPrefix: "close-reopen")

        // Step 2 — Close main window; assert app stays running and menu-bar status item exists.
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

        // Step 3 — Reopen main window from the menu-bar item.
        XCTContext.runActivity(named: "Step 3: Reopen main window from menu-bar item") { activity in
            statusItem.click()

            // Real QMenu action title from `app/gui.py:_setup_tray` and VM AX snapshot:
            // `MenuItem, identifier: 'qt_itemFired:', title: '显示主窗口'`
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

        // Step 5 — Press Cmd-Q and assert the app terminates within 15 s.
        quitAppWithCmdQAndAssertTerminated(app, screenshotName: "05-after-cmd-q-close-reopen")
    }

    // MARK: - Test 2: Browser Cookie login window -> Cmd-Q

    func testCookieLoginWindow() throws {
        let home = try CookieLoginGuard.verifiedHome()
        guard !installedBrowserBundleIDs.isEmpty else {
            throw XCTSkip("No supported browser installed in the guest")
        }
        for id in supportedBrowserBundleIDs {
            guard NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else {
                throw XCTSkip("A supported browser is already running")
            }
        }

        let app = try XCTUnwrap(self.app)
        app.launchEnvironment["HOME"] = home.path
        app.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        let activeMainWindow = try launchAppAndWaitForMainWindow(app, screenshotPrefix: "cookie-login")

        // Step 4 — Open Settings -> 网络与登录 -> site login button.
        XCTContext.runActivity(
            named: "Step 4: Verify browser Cookie login window"
        ) { activity in
            guard self.activateOwnedApp() else { return }

            // Open `SettingsPanel` (`app/gui.py:1012`: QShortcut('Ctrl+,') -> Cmd+, on macOS).
            app.typeKey(",", modifierFlags: .command)

            // Real AX node from VM snapshot:
            // `CheckBox, identifier: 'QApplication.MainWindow.central.SettingsPanel.Card.clear.NavItem', title: '网络与登录'`
            let networkNav = activeMainWindow.checkBoxes.matching(
                NSPredicate(
                    format: "identifier == %@ AND title == %@",
                    self.settingsNavIdentifier,
                    "网络与登录"
                )
            ).firstMatch
            XCTAssertTrue(
                networkNav.waitForExistence(timeout: 10),
                "Settings panel did not open or '网络与登录' CheckBox was not found after pressing Cmd+,"
            )
            networkNav.click()

            let settingsStack = activeMainWindow.groups[self.settingsStackIdentifier].firstMatch
            XCTAssertTrue(
                settingsStack.waitForExistence(timeout: 8),
                "Settings content container (\(self.settingsStackIdentifier)) did not appear"
            )

            // Real AX buttons under `self.sites_box` (YouTube, TikTok, X, Instagram, Vimeo, ...):
            // `Button, identifier: '...SettingsPanel.Card.QStackedWidget.SmoothScrollArea.qt_scrollarea_viewport.clear.clear.clear.primary', title: '登录'`
            // (The extra `.clear.` level distinguishes site login rows from PikPak/Telegram/其它网址.)
            guard let loginButton = self.findFirstSiteLoginButton(in: settingsStack) else {
                self.attachScreenshot(named: "04-site-login-button-missing", to: activity)
                XCTFail("Could not locate a site login button ('登录' / '重新登录') in SettingsPanel")
                return
            }

            XCTAssertTrue(loginButton.exists, "Site login button should exist")

            guard loginButton.isEnabled else {
                XCTFail("Login button disabled despite an installed browser")
                return
            }

            // A supported browser is installed: exercise the full browser Cookie login window flow.
            let baselineWindows = self.browserWindowCounts()
            loginButton.click()

            // `LoginDialog` (`app/login_ui.py`) is an in-window `ui.Dialog` overlay with
            // `取消` and `完成` buttons; in parallel it spawns Edge/Chrome/Brave via
            // `browser.open_plain(site.url, browser)`.
            let cancelDialogButton = activeMainWindow.buttons["取消"].firstMatch
            XCTAssertTrue(
                cancelDialogButton.waitForExistence(timeout: 10),
                "In-window LoginDialog ('取消' button) did not appear after clicking site login"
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
                guard let browser = NSRunningApplication.runningApplications(
                    withBundleIdentifier: spawned.bundleID
                ).first, browser.activate() else {
                    XCTFail("Cannot activate the browser to close its login window")
                    return
                }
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
            guard self.activateOwnedApp() else { return }
            self.dismissLoginDialog(in: activeMainWindow)
            self.closeSettingsPanel(in: app, mainWindow: activeMainWindow, settingsStack: settingsStack)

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

        quitAppWithCmdQAndAssertTerminated(app, screenshotName: "05-after-cmd-q-cookie-login")
    }

    // MARK: - Helpers

    private func launchAppAndWaitForMainWindow(
        _ app: XCUIApplication,
        screenshotPrefix: String
    ) throws -> XCUIElement {
        try launchOwnedApp()
        return XCTContext.runActivity(
            named: "Step 1: Launch app and wait for main window"
        ) { activity in
            let window = self.mainWindow(in: app)
            XCTAssertTrue(
                window.waitForExistence(timeout: 30),
                "Main window did not appear within 30 s (app state: \(app.state.rawValue))"
            )

            // First-run welcome tour (`TourPanel` in `app/help_ui.py`) is scheduled 700 ms after
            // `MainWindow.__init__` when `tour_shown` is false; dismiss it if present.
            let skipTourButton = window.buttons["跳过"].firstMatch
            if skipTourButton.waitForExistence(timeout: 2.5) {
                skipTourButton.click()
                _ = self.waitUntil(timeout: 5) { !skipTourButton.exists }
            }

            self.attachScreenshot(named: "01-launched-\(screenshotPrefix)", to: activity)
            return window
        }
    }

    private func quitAppWithCmdQAndAssertTerminated(
        _ app: XCUIApplication,
        screenshotName: String
    ) {
        XCTContext.runActivity(named: "Quit: Press Cmd-Q and assert termination") { activity in
            guard self.activateOwnedApp() else { return }

            app.typeKey("q", modifierFlags: .command)

            let terminated = app.wait(for: .notRunning, timeout: 15)
            self.attachScreenshot(named: screenshotName, to: activity)
            XCTAssertTrue(
                terminated,
                "App did not terminate within 15 s after Cmd-Q (state: \(app.state.rawValue))"
            )
        }
    }

    private func mainWindow(in app: XCUIApplication) -> XCUIElement {
        let titled = app.windows.matching(
            NSPredicate(format: "title IN %@", ["链接解析下载器", "LinkDownloader"])
        ).firstMatch
        return titled.exists ? titled : app.windows.firstMatch
    }

    /// Qt 6 (`QCocoaSystemTrayIcon`) creates an `NSStatusItem` inside the app's own process,
    /// exposed under `AXExtrasMenuBar` (`app.statusItems`) with no title/label, not under
    /// `com.apple.systemuiserver` or `com.apple.controlcenter`.
    private func findStatusItem(in app: XCUIApplication, timeout: TimeInterval) -> XCUIElement {
        let first = app.statusItems.firstMatch
        _ = first.waitForExistence(timeout: timeout)
        return first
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

    private func findFirstSiteLoginButton(in settingsStack: XCUIElement) -> XCUIElement? {
        let candidates = settingsStack.buttons.matching(
            NSPredicate(
                format: "identifier CONTAINS %@ AND title IN %@",
                ".clear.clear.clear.",
                ["登录", "重新登录"]
            )
        )
        guard candidates.firstMatch.waitForExistence(timeout: 8) else {
            return nil
        }

        let sorted = candidates.allElementsBoundByIndex
            .filter { $0.exists }
            .sorted { $0.frame.minY < $1.frame.minY }

        return sorted.first ?? candidates.firstMatch
    }

    private func browserWindowCounts() -> [String: Int] {
        var counts: [String: Int] = [:]
        for id in installedBrowserBundleIDs {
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
            for id in installedBrowserBundleIDs {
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

    private func dismissLoginDialog(in mainWindow: XCUIElement) {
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
    }

    private func closeSettingsPanel(
        in app: XCUIApplication,
        mainWindow: XCUIElement,
        settingsStack: XCUIElement
    ) {
        let closeBtn = mainWindow.buttons[settingsCloseButtonIdentifier].firstMatch
        if closeBtn.exists && closeBtn.isHittable {
            closeBtn.click()
        } else {
            app.typeKey(.escape, modifierFlags: [])
        }
        _ = waitUntil(timeout: 5) { !settingsStack.exists }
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
