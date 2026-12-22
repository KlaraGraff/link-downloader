import XCTest

final class DanmakuOverlayUITests: XCTestCase {
    override func tearDownWithError() throws {
        // Not in a `defer`: those are skipped when a failure stops the test, leaving the next one in landscape.
        XCUIDevice.shared.orientation = .portrait
    }

    func testVisibleItemsAndToggle() throws {
        guard let sample = ProcessInfo.processInfo.environment["LD_SAMPLE_VIDEO"] else {
            throw XCTSkip("Provide a silent video of at least 35 seconds via TEST_RUNNER_LD_SAMPLE_VIDEO")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("sample.mp4")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: sample), to: video)
        let messages = ["前方高能", "好漂亮！", "这个配色好看", "再看一遍", "来了来了", "一路顺风"]
        let rows = (0..<2000).map { i in
            let mode = i % 60 == 0 ? 4 : 1
            let color = i % 10 == 0 ? 16773376 : 16777215
            return "<d p=\"\(Double(i)/12),\(mode),25,\(color)\">\(messages[(i/2)%6])</d>"
        }
        try ("<i>" + rows.joined() + "</i>").write(to: root.appendingPathComponent("sample.xml"),
                                                    atomically: true, encoding: .utf8)
        let app = XCUIApplication()
        app.launchArguments = ["-LD_UITEST_ISOLATED", "-LD_UITEST_OPEN_PLAYER", video.path,
                               "-AppleLanguages", "(zh-Hans)",
                               // Hides choices saved by an earlier run: a value that is not data reads as unset.
                               "-player.danmaku", "default"]
        app.launch()
        defer { app.terminate() }
        let toggle = app.buttons["danmaku.toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        func expect(_ value: String) {
            print("AX query \(Date().timeIntervalSince1970)")
            let match = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: toggle)
            XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 5), .completed)
        }
        func capture(_ name: String) {
            sleep(1)
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        expect("visible")
        sleep(9)
        for orientation in ["portrait", "landscape"] {
            if orientation == "landscape" {
                print("Rotate \(Date().timeIntervalSince1970)")
                XCUIDevice.shared.orientation = .landscapeLeft
            }
            capture(orientation)
            print("Open sheet \(Date().timeIntervalSince1970)")
            app.buttons["danmaku.settings"].tap()
            let done = app.buttons["danmaku.done"]
            XCTAssertTrue(done.waitForExistence(timeout: 4))
            capture(orientation + "-settings")
            print("Close sheet \(Date().timeIntervalSince1970)")
            done.tap()
        }
        toggle.tap()
        expect("hidden")
        toggle.tap()
        expect("visible")
    }
}
