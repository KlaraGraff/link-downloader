import XCTest
@testable import LinkDownloader

@MainActor
final class LinkDownloaderTests: XCTestCase {
    func testGreetingsFillRemovesEmptyNicknameGracefully() {
        XCTAssertEqual(Greetings.fill("早上好，{n}", nickname: ""), "早上好")
        XCTAssertEqual(Greetings.fill("{n}，今天起得真早", nickname: ""), "今天起得真早")
        XCTAssertEqual(Greetings.fill("晚上好，{n}", nickname: "Maple"), "晚上好，Maple")
    }

    func testMotionConstantsAndReduceMotionFallback() {
        XCTAssertGreaterThan(Motion.drawerResponse, 0)
        XCTAssertGreaterThan(Motion.drawerDamping, 0.5)
        XCTAssertLessThan(Motion.buttonPressedScale, 1.0)
        XCTAssertEqual(
            Motion.resolve(Motion.drawerSpring, reduceMotion: true),
            Motion.reducedMotionFallback
        )
    }

    func testAppRouterDeepLinkNavigatesHomeAndStoresPendingURL() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "router-deeplink")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let router = AppRouter(torrentCachesDirectory: tempRoot)
        router.navigate(to: .settings)
        XCTAssertEqual(router.destination, .settings)

        let url = URL(string: "linkdl://parse?url=https%3A%2F%2Fwww.bilibili.com%2Fvideo%2FBV1GJ411x7h7")!
        router.handleIncomingURL(url)

        XCTAssertEqual(router.destination, .home)
        XCTAssertEqual(router.pendingInputText, "https://www.bilibili.com/video/BV1GJ411x7h7")
        XCTAssertFalse(router.isSidebarOpen)

        // The scheme of a test build (ios/Scripts/name_test_build.py).
        router.handleIncomingURL(URL(string: "linkdl-test://parse?url=https%3A%2F%2Fexample.com%2Fv")!)
        XCTAssertEqual(router.pendingInputText, "https://example.com/v")
    }

    func testPaletteResolvesLightDarkAndOled() {
        let light = Palette.resolve(colorScheme: .light, oledDark: false)
        let dark = Palette.resolve(colorScheme: .dark, oledDark: false)
        let oled = Palette.resolve(colorScheme: .dark, oledDark: true)

        XCTAssertFalse(light.isDark)
        XCTAssertTrue(dark.isDark)
        XCTAssertTrue(oled.isDark)
        XCTAssertNotEqual(dark.background, oled.background)
    }
}
