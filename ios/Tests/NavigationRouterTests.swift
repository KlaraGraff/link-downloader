import XCTest
@testable import LinkDownloader

@MainActor
final class NavigationRouterTests: XCTestCase {
    func testPushFromHomeToTasksUpdatesPathAndDisablesSidebarEdgeDrag() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "nav-push-tasks")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let router = AppRouter(torrentCachesDirectory: tempRoot)
        XCTAssertTrue(router.path.isEmpty)
        XCTAssertEqual(router.destination, .home)
        XCTAssertTrue(router.isSidebarEdgeDragEnabled)

        router.push(.tasks)

        XCTAssertEqual(router.path, [.tasks])
        XCTAssertEqual(router.destination, .tasks)
        XCTAssertFalse(router.isSidebarEdgeDragEnabled)
        XCTAssertFalse(router.isSidebarOpen)

        // Popping returns to Home root and re-enables sidebar edge drag.
        XCTAssertTrue(router.pop())
        XCTAssertTrue(router.path.isEmpty)
        XCTAssertEqual(router.destination, .home)
        XCTAssertTrue(router.isSidebarEdgeDragEnabled)
    }

    func testPopFromNestedSettingsAndTelegramPopsExactlyOneLevel() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "nav-pop-nested")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let router = AppRouter(torrentCachesDirectory: tempRoot)

        // Nested Telegram: Home -> Telegram -> Channel
        router.push(.telegram)
        router.push(.telegramChannel(url: "https://t.me/demo", title: "Demo"))
        XCTAssertEqual(router.path.count, 2)
        XCTAssertFalse(router.isSidebarEdgeDragEnabled)

        XCTAssertTrue(router.pop())
        XCTAssertEqual(router.path, [.telegram])
        XCTAssertEqual(router.destination, .telegram)
        XCTAssertFalse(router.isSidebarEdgeDragEnabled)

        // Nested Settings sheet on top of Telegram does not disturb main path.
        router.openSettings()
        router.pushSettings(.licenses)
        router.pushSettings(.termsDisclaimer)
        XCTAssertTrue(router.isSettingsSheetPresented)
        XCTAssertEqual(router.settingsPath, [.licenses, .termsDisclaimer])
        XCTAssertFalse(router.isSidebarEdgeDragEnabled)

        // First pop: Terms -> Licenses
        XCTAssertTrue(router.pop())
        XCTAssertTrue(router.isSettingsSheetPresented)
        XCTAssertEqual(router.settingsPath, [.licenses])

        // Second pop: Licenses -> Settings root
        XCTAssertTrue(router.pop())
        XCTAssertTrue(router.isSettingsSheetPresented)
        XCTAssertTrue(router.settingsPath.isEmpty)

        // Third pop: dismisses Settings sheet, leaving underlying Telegram route intact.
        XCTAssertTrue(router.pop())
        XCTAssertFalse(router.isSettingsSheetPresented)
        XCTAssertEqual(router.path, [.telegram])

        // Fourth pop: Telegram -> Home root.
        XCTAssertTrue(router.pop())
        XCTAssertTrue(router.path.isEmpty)
        XCTAssertTrue(router.isSidebarEdgeDragEnabled)
        XCTAssertFalse(router.pop())
    }

    func testSidebarSelectionReplacesTopRouteWithHomeAtRoot() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "nav-sidebar-replace")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let router = AppRouter(torrentCachesDirectory: tempRoot)
        router.push(.telegram)
        router.push(.telegramChannel(url: "https://t.me/demo", title: "Demo"))
        XCTAssertEqual(router.path.count, 2)

        // Selecting another section from sidebar keeps Home at root and replaces the top stack.
        router.isSidebarOpen = true
        router.navigate(to: .library(sectionID: 7))
        XCTAssertEqual(router.path, [.library(sectionID: 7)])
        XCTAssertEqual(router.destination, .library(sectionID: 7, focusSearch: false))
        XCTAssertFalse(router.isSidebarOpen)

        router.navigate(to: .pan)
        XCTAssertEqual(router.path, [.pan])
        XCTAssertEqual(router.destination, .pan)

        // Opening Settings from sidebar presents the sheet without clobbering the underlying route.
        router.navigate(to: .settings)
        XCTAssertTrue(router.isSettingsSheetPresented)
        XCTAssertEqual(router.path, [.pan])
        XCTAssertEqual(router.sidebarDestination, .pan)
        XCTAssertEqual(router.destination, .settings)

        // Selecting Home pops to root and dismisses Settings.
        router.navigate(to: .home)
        XCTAssertFalse(router.isSettingsSheetPresented)
        XCTAssertTrue(router.path.isEmpty)
        XCTAssertEqual(router.destination, .home)
    }

    func testDeepLinkAndPersistenceRestoreBuildExpectedRoutePath() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "nav-restore")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let suiteName = "io.github.klaragraff.linkdownloader.test.navrouter.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = AppRouter(
            userDefaults: defaults,
            restorePersistedDestination: true,
            torrentCachesDirectory: tempRoot
        )
        first.navigate(to: .tasks)
        XCTAssertEqual(first.path, [.tasks])

        let restoredTasks = AppRouter(
            userDefaults: defaults,
            restorePersistedDestination: true,
            torrentCachesDirectory: tempRoot
        )
        XCTAssertEqual(restoredTasks.path, [.tasks])
        XCTAssertFalse(restoredTasks.isSettingsSheetPresented)
        XCTAssertFalse(restoredTasks.isSidebarEdgeDragEnabled)

        // Deep link to Settings opens the Settings sheet on top of Home.
        restoredTasks.handleIncomingURL(URL(string: "linkdl://open?tab=settings")!)
        XCTAssertTrue(restoredTasks.isSettingsSheetPresented)
        XCTAssertEqual(restoredTasks.destination, .settings)

        let restoredSettings = AppRouter(
            userDefaults: defaults,
            restorePersistedDestination: true,
            torrentCachesDirectory: tempRoot
        )
        XCTAssertTrue(restoredSettings.isSettingsSheetPresented)
        XCTAssertTrue(restoredSettings.path.isEmpty)
        XCTAssertEqual(restoredSettings.destination, .settings)

        // Deep link parse URL dismisses Settings, returns to Home root, and stages URL.
        restoredSettings.handleIncomingURL(
            URL(string: "linkdl://parse?url=https%3A%2F%2Fexample.com%2Fwatch%3Fv%3D1")!
        )
        XCTAssertFalse(restoredSettings.isSettingsSheetPresented)
        XCTAssertTrue(restoredSettings.path.isEmpty)
        XCTAssertEqual(restoredSettings.destination, .home)
        XCTAssertEqual(restoredSettings.pendingInputText, "https://example.com/watch?v=1")
    }

    func testLibrarySearchNonceRetriggersSearchOnRepeatedTaps() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "nav-search-nonce")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let router = AppRouter(torrentCachesDirectory: tempRoot)
        XCTAssertEqual(router.searchFocusNonce, 0)
        XCTAssertFalse(router.shouldFocusLibrarySearch)

        router.navigate(to: .library(sectionID: nil, focusSearch: true))
        let firstNonce = router.searchFocusNonce
        XCTAssertEqual(firstNonce, 1)
        XCTAssertTrue(router.shouldFocusLibrarySearch)
        XCTAssertEqual(router.path, [.library(sectionID: nil)])

        // Tapping sidebar search a second time while already on Library increments the nonce.
        router.navigate(to: .library(sectionID: nil, focusSearch: true))
        XCTAssertEqual(router.searchFocusNonce, firstNonce + 1)
        XCTAssertTrue(router.shouldFocusLibrarySearch)

        // Navigating to Library normally clears shouldFocusLibrarySearch without bumping the nonce.
        router.navigate(to: .library(sectionID: 3, focusSearch: false))
        XCTAssertEqual(router.searchFocusNonce, firstNonce + 1)
        XCTAssertFalse(router.shouldFocusLibrarySearch)
    }
}
