import CoreKit
import SwiftUI
import XCTest
@testable import LinkDownloader

@MainActor
final class SidebarGestureTests: XCTestCase {
    private let containerWidth: CGFloat = 393
    private let drawerWidth: CGFloat = min(393 * 0.86, 360)

    func testEdgeGateRejectsInnerAreaVerticalDragAndNestedDepth() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "sidebar-edge-gate")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        XCTAssertLessThanOrEqual(SidebarGesturePolicy.edgeWidth, 20)

        let router = AppRouter(torrentCachesDirectory: tempRoot)
        XCTAssertTrue(router.isSidebarEdgeDragEnabled)

        // 1. Valid leading-edge horizontal drag on Home root locks to tracking.
        var validSession = SidebarDragSession()
        validSession.update(
            isOpen: false,
            edgeDragEnabled: router.isSidebarEdgeDragEnabled,
            startX: 12,
            translation: CGSize(width: 28, height: 4),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(validSession.phase, .tracking)
        XCTAssertEqual(validSession.signedOffset, 28, accuracy: 0.001)
        XCTAssertGreaterThan(
            SidebarGesturePolicy.progress(
                isOpen: false,
                signedDragOffset: validSession.signedOffset,
                drawerWidth: drawerWidth
            ),
            0
        )

        // 2. Inner-area drag (e.g. horizontal filter ScrollView or list row leading swipe at x = 24 pt) is rejected.
        var innerSession = SidebarDragSession()
        innerSession.update(
            isOpen: false,
            edgeDragEnabled: router.isSidebarEdgeDragEnabled,
            startX: 24,
            translation: CGSize(width: 60, height: 2),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(innerSession.phase, .rejected)
        XCTAssertEqual(innerSession.signedOffset, 0)

        // 3. Vertical or diagonal drag even inside the 20 pt edge locks to rejected and stays rejected if finger drifts horizontally.
        var verticalSession = SidebarDragSession()
        verticalSession.update(
            isOpen: false,
            edgeDragEnabled: router.isSidebarEdgeDragEnabled,
            startX: 8,
            translation: CGSize(width: 18, height: 20),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(verticalSession.phase, .rejected)
        verticalSession.update(
            isOpen: false,
            edgeDragEnabled: router.isSidebarEdgeDragEnabled,
            startX: 8,
            translation: CGSize(width: 90, height: 22),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(verticalSession.phase, .rejected)
        XCTAssertEqual(verticalSession.signedOffset, 0)

        // 4. Nested navigation depth disables edge drag completely even at x = 6 pt.
        router.push(.tasks)
        XCTAssertFalse(router.isSidebarEdgeDragEnabled)
        var nestedSession = SidebarDragSession()
        nestedSession.update(
            isOpen: false,
            edgeDragEnabled: router.isSidebarEdgeDragEnabled,
            startX: 6,
            translation: CGSize(width: 48, height: 0),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(nestedSession.phase, .rejected)
        XCTAssertEqual(nestedSession.signedOffset, 0)

        // 5. While open, vertical scrolling of the sidebar List locks to rejected and never closes the drawer.
        var openVerticalScroll = SidebarDragSession()
        openVerticalScroll.update(
            isOpen: true,
            edgeDragEnabled: false,
            startX: 160,
            translation: CGSize(width: -12, height: -28),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(openVerticalScroll.phase, .rejected)
        openVerticalScroll.update(
            isOpen: true,
            edgeDragEnabled: false,
            startX: 160,
            translation: CGSize(width: -90, height: -34),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(openVerticalScroll.phase, .rejected)
        XCTAssertEqual(openVerticalScroll.signedOffset, 0)
        XCTAssertNil(
            openVerticalScroll.resolveEnd(
                isOpen: true,
                translation: CGSize(width: -90, height: -34),
                velocity: CGSize(width: -200, height: -100),
                predictedEndTranslation: CGSize(width: -140, height: -50),
                drawerWidth: drawerWidth,
                layoutDirection: .leftToRight,
                reduceMotion: false
            )
        )
    }

    func testDragReversalStillAnimatesCleanlyWithoutSnap() {
        // 1. Opening drag that reverses and curves diagonally before release still resolves with animation.
        var openSession = SidebarDragSession()
        openSession.update(
            isOpen: false,
            edgeDragEnabled: true,
            startX: 10,
            translation: CGSize(width: 96, height: 4),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(openSession.phase, .tracking)

        // Finger reverses toward leading edge and moves diagonally downward.
        openSession.update(
            isOpen: false,
            edgeDragEnabled: true,
            startX: 10,
            translation: CGSize(width: 24, height: 64),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(openSession.phase, .tracking)
        XCTAssertEqual(openSession.signedOffset, 24, accuracy: 0.001)

        let openResolution = openSession.resolveEnd(
            isOpen: false,
            translation: CGSize(width: -12, height: 70),
            velocity: CGSize(width: -180, height: 80),
            predictedEndTranslation: CGSize(width: -40, height: 90),
            drawerWidth: drawerWidth,
            layoutDirection: .leftToRight,
            reduceMotion: false
        )
        XCTAssertNotNil(openResolution)
        XCTAssertEqual(openResolution?.shouldOpen, false)
        XCTAssertEqual(openResolution?.shouldAnimate, true)
        XCTAssertEqual(openResolution?.usesReducedMotionFade, false)

        // 2. Closing drag while open that reverses back right still animates cleanly back open.
        var closeSession = SidebarDragSession()
        closeSession.update(
            isOpen: true,
            edgeDragEnabled: false,
            startX: 240,
            translation: CGSize(width: -88, height: 6),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(closeSession.phase, .tracking)
        closeSession.update(
            isOpen: true,
            edgeDragEnabled: false,
            startX: 240,
            translation: CGSize(width: -16, height: 54),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(closeSession.phase, .tracking)
        let closeResolution = closeSession.resolveEnd(
            isOpen: true,
            translation: CGSize(width: 14, height: 60),
            velocity: CGSize(width: 160, height: 40),
            predictedEndTranslation: CGSize(width: 40, height: 70),
            drawerWidth: drawerWidth,
            layoutDirection: .leftToRight,
            reduceMotion: false
        )
        XCTAssertNotNil(closeResolution)
        XCTAssertEqual(closeResolution?.shouldOpen, true)
        XCTAssertEqual(closeResolution?.shouldAnimate, true)

        // 3. Reduce Motion still tracks progress for a smooth fade instead of a dead drag.
        var reducedSession = SidebarDragSession()
        reducedSession.update(
            isOpen: false,
            edgeDragEnabled: true,
            startX: 8,
            translation: CGSize(width: 130, height: 2),
            containerWidth: containerWidth,
            layoutDirection: .leftToRight
        )
        let reducedProgress = SidebarGesturePolicy.progress(
            isOpen: false,
            signedDragOffset: reducedSession.signedOffset,
            drawerWidth: drawerWidth
        )
        XCTAssertGreaterThan(reducedProgress, 0.3)
        let reducedResolution = reducedSession.resolveEnd(
            isOpen: false,
            translation: CGSize(width: 130, height: 2),
            velocity: CGSize(width: 240, height: 0),
            predictedEndTranslation: CGSize(width: 170, height: 2),
            drawerWidth: drawerWidth,
            layoutDirection: .leftToRight,
            reduceMotion: true
        )
        XCTAssertEqual(reducedResolution?.shouldOpen, true)
        XCTAssertEqual(reducedResolution?.shouldAnimate, true)
        XCTAssertEqual(reducedResolution?.usesReducedMotionFade, true)
    }

    func testRTLLayoutUsesTrailingScreenEdge() {
        // Physical left edge (x = 10) must NOT trigger drawer opening in RTL.
        var leftEdgeInRTL = SidebarDragSession()
        leftEdgeInRTL.update(
            isOpen: false,
            edgeDragEnabled: true,
            startX: 10,
            translation: CGSize(width: 60, height: 0),
            containerWidth: containerWidth,
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(leftEdgeInRTL.phase, .rejected)

        var leftEdgeLeftDragInRTL = SidebarDragSession()
        leftEdgeLeftDragInRTL.update(
            isOpen: false,
            edgeDragEnabled: true,
            startX: 10,
            translation: CGSize(width: -60, height: 0),
            containerWidth: containerWidth,
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(leftEdgeLeftDragInRTL.phase, .rejected)

        // Inner area 28 pt from right edge is outside the <= 20 pt edge zone.
        var innerRightInRTL = SidebarDragSession()
        innerRightInRTL.update(
            isOpen: false,
            edgeDragEnabled: true,
            startX: containerWidth - 28,
            translation: CGSize(width: -60, height: 0),
            containerWidth: containerWidth,
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(innerRightInRTL.phase, .rejected)

        // Physical right (trailing) edge within 20 pt dragging leftward opens the RTL drawer.
        var trailingEdgeInRTL = SidebarDragSession()
        trailingEdgeInRTL.update(
            isOpen: false,
            edgeDragEnabled: true,
            startX: containerWidth - 8,
            translation: CGSize(width: -64, height: 4),
            containerWidth: containerWidth,
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(trailingEdgeInRTL.phase, .tracking)
        XCTAssertEqual(trailingEdgeInRTL.signedOffset, 64, accuracy: 0.001)
        let openResolution = trailingEdgeInRTL.resolveEnd(
            isOpen: false,
            translation: CGSize(width: -140, height: 4),
            velocity: CGSize(width: -420, height: 0),
            predictedEndTranslation: CGSize(width: -200, height: 4),
            drawerWidth: drawerWidth,
            layoutDirection: .rightToLeft,
            reduceMotion: false
        )
        XCTAssertEqual(openResolution?.shouldOpen, true)
        XCTAssertEqual(openResolution?.shouldAnimate, true)

        // Closing an open drawer in RTL requires dragging rightward (positive width).
        var closeInRTL = SidebarDragSession()
        closeInRTL.update(
            isOpen: true,
            edgeDragEnabled: false,
            startX: 180,
            translation: CGSize(width: 96, height: 5),
            containerWidth: containerWidth,
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(closeInRTL.phase, .tracking)
        XCTAssertEqual(closeInRTL.signedOffset, -96, accuracy: 0.001)
        let closeResolution = closeInRTL.resolveEnd(
            isOpen: true,
            translation: CGSize(width: 140, height: 5),
            velocity: CGSize(width: 400, height: 0),
            predictedEndTranslation: CGSize(width: 200, height: 5),
            drawerWidth: drawerWidth,
            layoutDirection: .rightToLeft,
            reduceMotion: false
        )
        XCTAssertEqual(closeResolution?.shouldOpen, false)
        XCTAssertEqual(closeResolution?.shouldAnimate, true)
    }

    func testRecentDownloadPlayerPresentationSurvivesReduceMotionDrawerClose() async throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "sidebar-recent-player")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let router = AppRouter(torrentCachesDirectory: tempRoot)
        router.isSidebarOpen = true

        let presenter = RootMediaPresenter()
        let videoURL = tempRoot.appendingPathComponent("clip.mp4")
        let videoItem = HistoryItem(
            id: 1,
            title: "测试视频",
            platform: "Bilibili",
            sourceURL: "https://example.com/v/1",
            savedURI: videoURL.path,
            sizeBytes: 1_024
        )

        // Simulate Reduce Motion closing the compact drawer immediately while asset resolution finishes asynchronously.
        let videoTask = presenter.openRecentDownload(
            videoItem,
            isCompactDrawer: true,
            reduceMotion: true,
            router: router
        ) { _ in
            try? await Task.sleep(nanoseconds: 20_000_000)
            return .localFile(videoURL)
        }

        // Drawer is already closed before the async resolution finishes.
        XCTAssertFalse(router.isSidebarOpen)
        XCTAssertNil(presenter.playerTarget)

        await videoTask?.value

        // Root-level fullScreenCover player target is populated even after the drawer closed under Reduce Motion.
        XCTAssertEqual(presenter.playerTarget?.title, "测试视频")
        XCTAssertEqual(presenter.playerTarget?.source, .localFile(videoURL))
        XCTAssertNil(presenter.quickLookURL)

        // Photo Library video also routes to root-level MediaPlayerTarget.
        let photoItem = HistoryItem(
            id: 2,
            title: "相册视频",
            platform: "Douyin",
            sourceURL: "https://example.com/v/2",
            savedURI: "ph://asset-42",
            sizeBytes: 2_048
        )
        let photoTask = presenter.openRecentDownload(
            photoItem,
            isCompactDrawer: true,
            reduceMotion: true,
            router: router
        ) { _ in
            .photoLibrary(localIdentifier: "asset-42")
        }
        await photoTask?.value
        XCTAssertEqual(presenter.playerTarget?.title, "相册视频")
        XCTAssertEqual(presenter.playerTarget?.source, .photoLibrary(localIdentifier: "asset-42"))
        XCTAssertNil(presenter.quickLookURL)

        // Non-playable local files route to root-level QuickLook and clear playerTarget.
        let docURL = tempRoot.appendingPathComponent("notes.pdf")
        let docItem = HistoryItem(
            id: 3,
            title: "附件文档",
            platform: "Pan",
            sourceURL: "https://example.com/d/3",
            savedURI: docURL.path,
            sizeBytes: 512
        )
        let docTask = presenter.openRecentDownload(
            docItem,
            isCompactDrawer: true,
            reduceMotion: true,
            router: router
        ) { _ in
            .localFile(docURL)
        }
        await docTask?.value
        XCTAssertNil(presenter.playerTarget)
        XCTAssertEqual(presenter.quickLookURL, docURL)

        // Missing asset falls back to navigating to Library with toast.
        let missingItem = HistoryItem(
            id: 4,
            title: "丢失文件",
            platform: "Bilibili",
            sourceURL: "https://example.com/v/4",
            savedURI: "/nonexistent/clip.mp4",
            sizeBytes: 128,
            sectionID: 9
        )
        let missingTask = presenter.openRecentDownload(
            missingItem,
            isCompactDrawer: true,
            reduceMotion: true,
            router: router
        ) { _ in
            .missing
        }
        await missingTask?.value
        XCTAssertEqual(router.path, [.library(sectionID: 9)])
        XCTAssertNotNil(router.toastMessage)
    }

    func testCompactSettingsRowUsesClearBackgroundInsteadOfWhiteDefaultHighlight() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "sidebar-settings-row-bg")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let router = AppRouter(torrentCachesDirectory: tempRoot)
        XCTAssertEqual(router.sidebarDestination, .home)

        // Compact drawer on Home: only Home is selected; Settings explicitly uses `.clear` (never `.systemDefault`).
        XCTAssertEqual(
            SidebarCompactRowBackground.resolve(
                destination: .home,
                selectedDestination: router.sidebarDestination,
                isCompactDrawer: true
            ),
            .selected
        )
        XCTAssertEqual(
            SidebarCompactRowBackground.resolve(
                destination: .settings,
                selectedDestination: router.sidebarDestination,
                isCompactDrawer: true
            ),
            .clear
        )
        XCTAssertEqual(
            SidebarCompactRowBackground.resolve(
                destination: .tasks,
                selectedDestination: router.sidebarDestination,
                isCompactDrawer: true
            ),
            .clear
        )

        // Opening and dismissing the Settings sheet leaves Settings clear and Home selected.
        router.openSettings()
        XCTAssertEqual(
            SidebarCompactRowBackground.resolve(
                destination: .settings,
                selectedDestination: router.sidebarDestination,
                isCompactDrawer: true
            ),
            .clear
        )
        router.dismissSettings()
        XCTAssertEqual(
            SidebarCompactRowBackground.resolve(
                destination: .home,
                selectedDestination: router.sidebarDestination,
                isCompactDrawer: true
            ),
            .selected
        )
        XCTAssertEqual(
            SidebarCompactRowBackground.resolve(
                destination: .settings,
                selectedDestination: router.sidebarDestination,
                isCompactDrawer: true
            ),
            .clear
        )

        // Regular-width iPad split view fills only the current page's row; the rest keep the system background.
        XCTAssertEqual(
            SidebarCompactRowBackground.resolve(
                destination: .home,
                selectedDestination: router.sidebarDestination,
                isCompactDrawer: false
            ),
            .selected
        )
        XCTAssertEqual(
            SidebarCompactRowBackground.resolve(
                destination: .settings,
                selectedDestination: router.sidebarDestination,
                isCompactDrawer: false
            ),
            .systemDefault
        )
    }
}
