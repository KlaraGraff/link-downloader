import XCTest

/// Quit paths and "打开所在文件夹" (reveal in Finder) for the installed app, each with its own temp data dir.
///
/// Quit: Cmd-Q reaches `_QuitFilter` -> `closeEvent` -> `_shutdown()` (app/gui.py). The test deletes config.json
/// while the app runs, quits, and checks the app ended, wrote config.json again (with the window geometry saved by
/// `_shutdown`) and left no crash report. The Dock "Quit" and logout quits are Apple Events, which the sandboxed
/// runner cannot send (and the Dock menu is not in its AX tree): `vm_system_quit_check.sh dock|logout` covers them.
///
/// Reveal a seeded download from the native list with Command-R or the legacy hover button.
/// XCTest cannot drive Qt context menus because QMenu never posts AXMenuOpened.
final class QuitAndRevealTests: XCTestCase {

    private let targetBundleID = "io.github.linkdownloader.mac"
    private let appNames = ["链接解析下载器", "LinkDownloader"]
    private var data: TempAppData!
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication(bundleIdentifier: targetBundleID)
        if app.state != .notRunning {
            app.terminate()
            _ = app.wait(for: .notRunning, timeout: 10)
        }
        data = try TempAppData()
        data.configure(app)
    }

    override func tearDownWithError() throws {
        if let app, app.state != .notRunning {
            app.terminate()
            _ = app.wait(for: .notRunning, timeout: 10)
        }
        data?.remove()
    }

    // MARK: - Quit paths

    func testCmdQSavesSettingsAndExits() throws {
        try runQuit(named: "cmd-q") {
            if self.app.state != .runningForeground {
                self.app.activate()
            }
            self.app.typeKey("q", modifierFlags: .command)
        }
    }

    // MARK: - Reveal in Finder

    func testRevealFromHistoryRowSelectsFileInFinder() throws {
        try revealFromHistory(legacy: ProcessInfo.processInfo.environment["LD_BOUNDED_HISTORY"] == "0")
    }

    func testRevealFromLegacyHistoryRowSelectsFileInFinder() throws {
        try revealFromHistory(legacy: true)
    }

    private func revealFromHistory(legacy: Bool) throws {
        if legacy {
            app.launchEnvironment["LD_BOUNDED_HISTORY"] = "0"
        }
        let title = "界面测试视频历史"
        // Two newer records first: the target row then sits below the top-right notification banners (Chrome's
        // first-run prompts, "Data Access Blocked" for the runner's temp folder), which would catch the hover.
        let file = try data.seedDownload(title: title, folderName: "ld-uitest-history", fileName: "uitest-history.mp4",
                                         newerRecords: 2)
        try data.writeConfig(["library_view": "list"])
        let window = launchAndWaitForMainWindow()
        openDownloadedVideos(in: window)

        XCTContext.runActivity(named: "Reveal the History download in Finder") { activity in
            if !legacy {
                let list = window.descendants(matching: .any).matching(
                    NSPredicate(format: "identifier ENDSWITH %@", "HistoryList")
                ).firstMatch
                let row = list.descendants(matching: .any).matching(
                    NSPredicate(format: "title == %@ OR label == %@ OR value == %@", title, title, title)
                ).firstMatch
                guard row.waitForExistence(timeout: 10) else {
                    self.attachTree(to: activity)
                    XCTFail("Accessible History row missing for \(title)")
                    return
                }
                row.click()
                self.app.typeKey("r", modifierFlags: .command)
                return
            }

            let rowTitle = window.staticTexts.matching(
                NSPredicate(format: "value == %@ AND identifier ENDSWITH %@", title, "HistoryRow.rowLabel")
            ).firstMatch
            guard rowTitle.waitForExistence(timeout: 10) else {
                self.attachTree(to: activity)
                XCTFail("History row '\(title)' not found")
                return
            }
            // The row's buttons (app/history_rows.py: 打开, 打开所在文件夹, 重新解析, 删除, 更多; 30 px + 2 px gaps,
            // ending where the title ends while they are hidden) only appear on hover and have no AX node of their
            // own, so click the second one by position. The row's context menu is a Qt menu, which XCTest cannot
            // drive (see the class comment).
            let folderButton = rowTitle.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: rowTitle.frame.width - 111, dy: 23))
            folderButton.hover()
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            self.attachScreenshot(named: "history-row-hover", to: activity)
            folderButton.click()
        }
        assertFinderSelects(file)
        quitApp()
    }

    // MARK: - Helpers

    private func runQuit(named name: String, quit: () -> Void) throws {
        _ = launchAndWaitForMainWindow()
        try FileManager.default.removeItem(at: data.configURL)
        let started = Date()

        XCTContext.runActivity(named: "Quit via \(name)") { activity in
            quit()
            let ended = app.wait(for: .notRunning, timeout: 15)
            attachScreenshot(named: "after-quit-\(name)", to: activity)
            XCTAssertTrue(ended, "App did not exit within 15 s after the \(name) quit (state \(app.state.rawValue))")
        }
        XCTContext.runActivity(named: "Settings were saved on the way out") { _ in
            guard let raw = try? Data(contentsOf: data.configURL),
                  let config = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                XCTFail("config.json was not written again during the \(name) quit")
                return
            }
            let geometry = config["window_geometry"] as? String ?? ""
            XCTAssertFalse(geometry.isEmpty, "window_geometry missing from config.json after the \(name) quit")
        }
        assertNoNewCrashReport(since: started)
    }

    private func launchAndWaitForMainWindow() -> XCUIElement {
        XCTContext.runActivity(named: "Launch app with a temp data dir") { activity in
            app.launch()
            let window = mainWindow()
            XCTAssertTrue(window.waitForExistence(timeout: 30), "Main window did not appear within 30 s")
            let skipTour = window.buttons["跳过"].firstMatch
            if skipTour.waitForExistence(timeout: 2) {
                skipTour.click()
            }
            attachScreenshot(named: "launched", to: activity)
            return window
        }
    }

    private func mainWindow() -> XCUIElement {
        let titled = app.windows.matching(NSPredicate(format: "title IN %@", appNames)).firstMatch
        return titled.exists ? titled : app.windows.firstMatch
    }

    /// Sidebar 历史记录, then the 已下载的视频 filter chip (app/history_page.py `_build_hist_filters`).
    private func openDownloadedVideos(in window: XCUIElement) {
        XCTContext.runActivity(named: "Open 历史记录 -> 已下载的视频") { activity in
            let history = window.descendants(matching: .any).matching(
                NSPredicate(format: "title == %@ AND identifier ENDSWITH %@", "历史记录", "NavItem")
            ).firstMatch
            guard history.waitForExistence(timeout: 10) else {
                attachTree(to: activity)
                XCTFail("Sidebar item 历史记录 not found")
                return
            }
            history.click()
            let chip = window.descendants(matching: .any).matching(
                NSPredicate(format: "title BEGINSWITH %@", "已下载的视频")
            ).firstMatch
            guard chip.waitForExistence(timeout: 10) else {
                attachTree(to: activity)
                XCTFail("Filter chip 已下载的视频 not found")
                return
            }
            chip.click()
            attachScreenshot(named: "downloaded-videos", to: activity)
        }
    }

    private func assertFinderSelects(_ file: URL) {
        XCTContext.runActivity(named: "Finder shows the folder with the file selected") { activity in
            let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
            let folder = file.deletingLastPathComponent().lastPathComponent
            let window = finder.windows.matching(NSPredicate(format: "title == %@", folder)).firstMatch
            let opened = window.waitForExistence(timeout: 15)
            attachScreenshot(named: "finder-\(folder)", to: activity)
            XCTAssertTrue(opened, "Finder did not open a window for \(folder)")
            let stem = file.deletingPathExtension().lastPathComponent
            let selected = window.descendants(matching: .any).matching(
                NSPredicate(format: "selected == true AND (title CONTAINS %@ OR label CONTAINS %@ OR value CONTAINS %@)",
                            stem, stem, stem)
            ).firstMatch
            if !selected.waitForExistence(timeout: 5) {
                activity.add(XCTAttachment(string: finder.debugDescription))
                XCTFail("\(file.lastPathComponent) is not selected in the Finder window")
            }
            window.typeKey("w", modifierFlags: .command)
        }
    }

    private func quitApp() {
        app.activate()
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 15), "App did not exit after Cmd-Q")
    }

    /// Crash reports for the app's executable (`LinkDownloader`) written since `since`.
    private func assertNoNewCrashReport(since: Date) {
        XCTContext.runActivity(named: "No crash report") { activity in
            RunLoop.current.run(until: Date().addingTimeInterval(3))     // ReportCrash writes a moment later
            let home = String(cString: getpwuid(getuid()).pointee.pw_dir)
            let dir = URL(fileURLWithPath: home).appendingPathComponent("Library/Logs/DiagnosticReports")
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
                activity.add(XCTAttachment(string: "\(dir.path) not readable from the test runner"))
                return
            }
            let fresh = names.filter { name in
                guard name.hasPrefix("LinkDownloader"),
                      let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path),
                      let modified = attrs[.modificationDate] as? Date else { return false }
                return modified >= since.addingTimeInterval(-1)
            }
            XCTAssertTrue(fresh.isEmpty, "New crash report(s): \(fresh)")
        }
    }

    private func note(_ text: String, to activity: XCTActivity) {
        let attachment = XCTAttachment(string: text)
        attachment.name = "note"
        attachment.lifetime = .keepAlways
        activity.add(attachment)
    }

    private func attachTree(to activity: XCTActivity) {
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "ax-tree"
        tree.lifetime = .keepAlways
        activity.add(tree)
        attachScreenshot(named: "failure", to: activity)
    }

    private func attachScreenshot(named name: String, to activity: XCTActivity) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        activity.add(attachment)
    }
}
