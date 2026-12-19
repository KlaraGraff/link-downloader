import XCTest

final class PerfFlowTests: XCTestCase {
    @MainActor func testRoutes() throws {
        let app = XCUIApplication()
        continueAfterFailure = false
        defer { app.terminate() }
        for name in ["下载", "历史记录", "网盘", "Telegram", "设置", "player"] {
            app.launchArguments = ["-LD_UITEST_ISOLATED"]
            if name == "player" {
                let clip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "silent", withExtension: "mp4"))
                app.launchArguments += ["-LD_UITEST_OPEN_PLAYER", clip.path]
            }
            let start = ProcessInfo.processInfo.systemUptime
            app.launch()
            if name == "player" {
                XCTAssertTrue(app.otherElements["mediaPlayer.video"].waitForExistence(timeout: 10))
                print("PERF launch_player_ms \((ProcessInfo.processInfo.systemUptime-start)*1000)")
            } else {
                let menu = app.buttons["打开侧边栏"]
                XCTAssertTrue(menu.waitForExistence(timeout: 10))
                print("PERF launch_home_ms \((ProcessInfo.processInfo.systemUptime-start)*1000)")
                if name != "下载" { menu.tap() }
                let destination = app.buttons[name == "下载" ? "下载列表" : name].firstMatch
                XCTAssertTrue(destination.waitForExistence(timeout: 5))
                let tap = ProcessInfo.processInfo.systemUptime
                destination.tap()
                XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 8))
                print("PERF route \(name) tap_to_nav_ms \((ProcessInfo.processInfo.systemUptime-tap)*1000)")
            }
            app.terminate()
        }
    }
}
