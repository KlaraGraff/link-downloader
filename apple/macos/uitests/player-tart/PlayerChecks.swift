import AppKit
import XCTest

final class PlayerChecks: GuestAppTestCase {
    private let helperID = "io.github.linkdownloader.mac.player"
    private let fixture = URL(fileURLWithPath: "/private/tmp/link-player-fixture")
    private let title = "A.v2 中文 (2)"

    private func element(_ predicate: String, _ text: String) throws -> XCUIElement {
        let result = app.windows.firstMatch.descendants(matching: .any)
            .matching(NSPredicate(format: predicate, text)).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10), "Missing \(text)")
        return result
    }

    func testHistory() throws {
        XCTAssertTrue(NSRunningApplication.runningApplications(withBundleIdentifier: helperID).isEmpty)
        let file = try data.seedDownload(title: title, folderName: "media", fileName: title + ".mp4",
                                         newerRecords: 2)
        try Data(contentsOf: fixture.appendingPathComponent(file.lastPathComponent)).write(to: file)
        try FileManager.default.copyItem(at: fixture.appendingPathComponent("弹幕数据"),
                                         to: file.deletingLastPathComponent().appendingPathComponent("弹幕数据"))
        try data.writeConfig(["library_view": "list"])
        app.launchEnvironment["LD_MAC_PLAYER"] = nil
        app.launchEnvironment["LD_BOUNDED_HISTORY"] = "0"  // the row identifiers below are the old list's
        try launchOwnedApp()
        try element("title == %@ AND identifier ENDSWITH 'NavItem'", "历史记录").click()
        try element("title BEGINSWITH %@", "已下载的视频").click()
        let row = try element("value == %@ AND identifier ENDSWITH 'HistoryRow.rowLabel'", title)
        try clickPlay(row)
        try verifyPlayer(expectXML: true)
    }

    func testTask() throws {
        XCTAssertTrue(NSRunningApplication.runningApplications(withBundleIdentifier: helperID).isEmpty)
        let url = "http://127.0.0.1:18929/missing.mp4"
        let info = ["id": "tart", "title": "TartTask", "url": url, "webpage_url": url,
                    "ext": "mp4", "format_id": "0", "extractor": "generic", "extractor_key": "Generic",
                    "protocol": "http", "vcodec": "h264", "acodec": "none"]
        let task: [String: Any] = [
            "video": ["url": url, "info": info, "title": "TartTask", "platform": "Generic", "uploader": ""],
            "option": ["label": "540p", "format": "0", "tag": "540p", "kind": "video"],
            "out_dir": data.downloads.path,
        ]
        try JSONSerialization.data(withJSONObject: [task]).write(to: data.dataDir.appendingPathComponent("tasks.json"))
        app.launchEnvironment["LD_MAC_PLAYER"] = nil
        app.launchEnvironment["LD_DEFER_TASK_CARDS"] = "1"
        try launchOwnedApp()
        try element("title == %@ AND identifier ENDSWITH 'NavItem'", "下载").click()
        try element("title == %@", "全部继续").click()
        let row = try element("value BEGINSWITH %@", "TartTask")
        _ = try element("value BEGINSWITH %@", "已完成")
        let files = try FileManager.default.contentsOfDirectory(at: data.downloads, includingPropertiesForKeys: nil)
        let downloaded = try XCTUnwrap(files.first { $0.pathExtension == "mp4" })
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: downloaded.path,
            andPath: fixture.appendingPathComponent("missing.mp4").path))
        try clickPlay(row)
        try verifyPlayer(expectXML: false)
    }

    private func clickPlay(_ row: XCUIElement) throws {
        XCTAssertTrue(activateOwnedApp())
        // Avoid XCTest waiting for AXMenuOpened, which Qt never emits.
        XCUIElement.perform(withKeyModifiers: .control) {
            let pt = row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
            pt.click(forDuration: 0.1, thenDragTo: pt.withOffset(CGVector(dx: 1, dy: 1)))
        }
        let play = app.menuItems["播放"]
        XCTAssertTrue(play.waitForExistence(timeout: 4))
        let rect = play.frame, origin = row.frame.origin
        row.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: rect.midX - origin.x, dy: rect.midY - origin.y)).click()
    }

    private func verifyPlayer(expectXML: Bool) throws {
        let proof = try XCTUnwrap(FixtureLaunch.read(in: data.dataDir))
        let helperURL = URL(fileURLWithPath: "/Applications/链接解析下载器.app/Contents/Helpers/LinkPlayer.app")
        let player = XCUIApplication(url: helperURL)
        let deadline = Date().addingTimeInterval(12)
        var birth: UInt64?
        func owned() -> Bool {
            let instances = NSRunningApplication.runningApplications(withBundleIdentifier: helperID)
            guard instances.count == 1, let process = instances.first,
                  process.executableURL?.path == helperURL.appendingPathComponent("Contents/MacOS/LinkPlayer").path,
                  proof == FixtureLaunch.read(in: data.dataDir),
                  process == NSWorkspace.shared.frontmostApplication, process.isActive else { return false }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(process.processIdentifier, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_ppid == proof.pid else { return false }
            let token = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
            if birth == nil { birth = token }
            return birth == token
        }
        while !owned(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        guard owned() else { return XCTFail("No owned foreground helper") }
        XCTAssertTrue(player.windows.firstMatch.waitForExistence(timeout: 5))
        if expectXML {
            let settings = player.buttons["弹幕设置"]
            XCTAssertTrue(settings.waitForExistence(timeout: 4))
            guard owned() else { return XCTFail("Focus lost") }
            settings.click()
            XCTAssertTrue(player.buttons["完成"].waitForExistence(timeout: 4))
            guard owned() else { return XCTFail("Focus lost") }
            player.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(player.buttons["完成"].waitForNonExistence(timeout: 3))
        } else {
            XCTAssertFalse(player.buttons["弹幕设置"].waitForExistence(timeout: 2))
            XCTAssertFalse(player.buttons["显示弹幕"].exists)
        }
        guard owned() else { return XCTFail("Focus lost") }
        player.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 12))
        XCTAssertTrue(player.wait(for: .notRunning, timeout: 8))
    }
}
