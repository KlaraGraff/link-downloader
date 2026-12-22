import SwiftUI
import UIKit
import XCTest
@testable import LinkDownloader

/// Hosts the real `RootView` at iPad width and checks that SwiftUI keeps the page the router asked for.
@MainActor
final class SplitViewNavigationTests: XCTestCase {
    private var tempRoot: URL!
    private var window: UIWindow!
    private var originalRoot: UIViewController?

    override func setUp() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "The split view layout is checked on iPad")
        tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "split-view-navigation")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = try XCTUnwrap(scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first)
        originalRoot = window.rootViewController
    }

    override func tearDown() async throws {
        if let window {
            window.rootViewController = originalRoot
            window.makeKeyAndVisible()
        }
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        originalRoot = nil
        window = nil
        tempRoot = nil
    }

    func testPushAndSidebarNavigationKeepThePath() async throws {
        let router = AppRouter(torrentCachesDirectory: tempRoot)
        host(router, width: .regular)
        try await settle()

        router.push(.tasks)
        try await assertPage("下载", path: [.tasks], router: router)

        router.navigate(to: .pan)
        try await assertPage("网盘", path: [.pan], router: router)
        router.navigate(to: .library(sectionID: nil))
        try await assertPage("历史记录", path: [.library(sectionID: nil)], router: router)

        router.navigate(to: .home)
        try await settle()
        XCTAssertEqual(router.path, [])
        XCTAssertFalse(navigationBarTitles().contains("历史记录"))
    }

    func testOpeningStraightOntoEachPage() async throws {
        let pages: [(AppRoute, String)] = [
            (.tasks, "下载"), (.library(sectionID: nil), "历史记录"), (.pan, "网盘"),
            (.telegram, "Telegram"), (.help, "新手帮助")
        ]
        for (route, title) in pages {
            let router = AppRouter(torrentCachesDirectory: tempRoot)
            router.path = [route]
            host(router, width: .regular)
            try await assertPage(title, path: [route], router: router)
        }
    }

    /// Split View and small windows switch the app to the iPhone layout and back.
    func testNarrowAndWideAgainKeepThePage() async throws {
        let router = AppRouter(torrentCachesDirectory: tempRoot)
        let controller = host(router, width: .regular)
        try await settle()
        router.push(.tasks)
        try await assertPage("下载", path: [.tasks], router: router)

        controller.traitOverrides.horizontalSizeClass = .compact
        try await assertPage("下载", path: [.tasks], router: router)
        controller.traitOverrides.horizontalSizeClass = .regular
        try await assertPage("下载", path: [.tasks], router: router)
    }

    // MARK: - Helpers

    @discardableResult
    private func host(_ router: AppRouter, width: UIUserInterfaceSizeClass) -> UIViewController {
        let controller = UIHostingController(
            rootView: RootView().environment(router).environment(AppEnvironment.preview)
        )
        controller.traitOverrides.horizontalSizeClass = width
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return controller
    }

    /// The reset came 15–35 ms after a push, so look only once the UI has been quiet for much longer.
    private func settle() async throws {
        try await Task.sleep(nanoseconds: 1_000_000_000)
    }

    private func assertPage(
        _ title: String, path: [AppRoute], router: AppRouter,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await settle()
        XCTAssertEqual(router.path, path, file: file, line: line)
        XCTAssertTrue(navigationBarTitles().contains(title),
                      "Expected \(title), found \(navigationBarTitles())", file: file, line: line)
    }

    private func navigationBarTitles() -> [String] {
        func bars(in view: UIView) -> [UINavigationBar] {
            (view as? UINavigationBar).map { [$0] } ?? view.subviews.flatMap(bars)
        }
        return bars(in: window).compactMap { $0.topItem?.title }
    }
}
