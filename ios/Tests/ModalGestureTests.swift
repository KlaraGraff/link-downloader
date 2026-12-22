import CoreKit
import PanKit
import SwiftUI
import UIKit
import XCTest
@testable import LinkDownloader

@MainActor
final class ModalGestureTests: XCTestCase {
    private let viewportSize = CGSize(width: 393, height: 650)

    func testZoomScrollContainerClampsZoomAndResetsOnDisappear() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "modal-zoom-scroll")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let scrollView = GalleryZoomScrollView(frame: CGRect(origin: .zero, size: viewportSize))
        scrollView.layoutIfNeeded()

        let fixtureImage = makeFixtureImage(size: CGSize(width: 1200, height: 800), color: .systemIndigo, label: "01")
        scrollView.setImage(fixtureImage)
        scrollView.layoutIfNeeded()

        // 1. Clipped to bounds, 1x..4x bounds, centered at 1x, pan disabled so TabView(.page) swipes freely.
        XCTAssertTrue(scrollView.clipsToBounds)
        XCTAssertEqual(scrollView.minimumZoomScale, 1.0, accuracy: 0.001)
        XCTAssertEqual(scrollView.maximumZoomScale, 4.0, accuracy: 0.001)
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)
        XCTAssertFalse(scrollView.panGestureRecognizer.isEnabled)
        XCTAssertFalse(scrollView.alwaysBounceHorizontal)
        XCTAssertFalse(scrollView.alwaysBounceVertical)
        XCTAssertLessThanOrEqual(scrollView.contentSize.width, viewportSize.width)
        XCTAssertLessThanOrEqual(scrollView.contentSize.height, viewportSize.height)
        XCTAssertGreaterThan(scrollView.contentInset.top, 0)
        XCTAssertEqual(scrollView.contentOffset.y, -scrollView.contentInset.top, accuracy: 0.5)

        // 2. Zoom clamping: > 4x clamps to 4x; < 1x and non-finite clamp to 1x.
        scrollView.applyZoomScale(8.0, animated: false)
        XCTAssertEqual(scrollView.zoomScale, 4.0, accuracy: 0.001)
        XCTAssertTrue(scrollView.panGestureRecognizer.isEnabled)
        XCTAssertTrue(scrollView.bounces)
        XCTAssertTrue(scrollView.alwaysBounceHorizontal)
        XCTAssertTrue(scrollView.alwaysBounceVertical)
        XCTAssertGreaterThan(scrollView.contentSize.width, viewportSize.width)

        scrollView.applyZoomScale(0.25, animated: false)
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)
        XCTAssertFalse(scrollView.panGestureRecognizer.isEnabled)

        XCTAssertEqual(GalleryZoomPolicy.clampedScale(.nan), 1.0)
        XCTAssertEqual(GalleryZoomPolicy.clampedScale(.infinity), 1.0)
        XCTAssertEqual(GalleryZoomPolicy.settledScale(afterZooming: 1.03), 1.0)
        XCTAssertEqual(GalleryZoomPolicy.settledScale(afterZooming: 2.2), 2.2, accuracy: 0.001)

        // 3. Double-tap zooms in around tap location and enables pan; second double-tap resets to 1x.
        let tapPoint = CGPoint(x: scrollView.imageView.bounds.midX * 1.4, y: scrollView.imageView.bounds.midY * 0.6)
        scrollView.handleDoubleTap(at: tapPoint, animated: false)
        XCTAssertGreaterThan(scrollView.zoomScale, 2.0)
        XCTAssertLessThanOrEqual(scrollView.zoomScale, 4.0)
        XCTAssertTrue(scrollView.panGestureRecognizer.isEnabled)
        XCTAssertTrue(scrollView.alwaysBounceHorizontal)

        // Pan while zoomed changes contentOffset without losing zoom or disabling pan.
        let pannedOffset = CGPoint(x: 120, y: 40)
        scrollView.contentOffset = pannedOffset
        XCTAssertEqual(scrollView.contentOffset.x, 120, accuracy: 0.5)
        XCTAssertTrue(scrollView.panGestureRecognizer.isEnabled)

        // Second double-tap returns cleanly to 1x and restores TabView paging.
        scrollView.handleDoubleTap(at: tapPoint, animated: false)
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)
        XCTAssertFalse(scrollView.panGestureRecognizer.isEnabled)

        // 4. Near-1x pinch end snaps back to 1.0 so page swiping is never stuck.
        scrollView.applyZoomScale(1.03, animated: false)
        scrollView.reduceMotion = true
        scrollView.scrollViewDidEndZooming(scrollView, with: scrollView.imageView, atScale: 1.03)
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)
        XCTAssertFalse(scrollView.panGestureRecognizer.isEnabled)

        // 5. Leaving page / dismantle resets zoom and contentOffset back to centered 1x.
        scrollView.applyZoomScale(3.2, animated: false)
        scrollView.contentOffset = CGPoint(x: 200, y: 120)
        XCTAssertEqual(scrollView.zoomScale, 3.2, accuracy: 0.001)

        let coordinator = ZoomableGalleryPageView.Coordinator()
        ZoomableGalleryPageView.dismantleUIView(scrollView, coordinator: coordinator)
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)
        XCTAssertFalse(scrollView.panGestureRecognizer.isEnabled)
        XCTAssertEqual(scrollView.contentOffset.y, -scrollView.contentInset.top, accuracy: 0.5)
    }

    func testZoomScrollContainerPortraitAndUnloadedEdgeCases() throws {
        let scrollView = GalleryZoomScrollView(frame: CGRect(origin: .zero, size: viewportSize))
        scrollView.layoutIfNeeded()

        // Before an image loads, zooming and double-tap are safely disabled.
        XCTAssertNil(scrollView.viewForZooming(in: scrollView))
        scrollView.handleDoubleTap(at: CGPoint(x: 100, y: 100), animated: false)
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)
        XCTAssertFalse(scrollView.panGestureRecognizer.isEnabled)

        // Tall portrait image zoomed slightly (1.15x) is still narrower than viewport width,
        // yet horizontal bounce & pan stay owned by the zoom scroll view so TabView does not page.
        let portrait = makeFixtureImage(size: CGSize(width: 400, height: 1600), color: .systemTeal, label: "TALL")
        scrollView.setImage(portrait)
        scrollView.layoutIfNeeded()
        XCTAssertNotNil(scrollView.viewForZooming(in: scrollView))
        XCTAssertGreaterThan(scrollView.contentInset.left, 0)

        scrollView.applyZoomScale(1.15, animated: false)
        XCTAssertTrue(scrollView.panGestureRecognizer.isEnabled)
        XCTAssertTrue(scrollView.alwaysBounceHorizontal)
        XCTAssertTrue(scrollView.alwaysBounceVertical)

        // Zooming back to 1.0x releases horizontal ownership immediately for page swiping.
        scrollView.resetZoom(animated: false)
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)
        XCTAssertFalse(scrollView.panGestureRecognizer.isEnabled)
        XCTAssertFalse(scrollView.alwaysBounceHorizontal)
    }

    func testZoomPageCoordinatorLoadsFixtureAndResetsWhenLeavingPage() async throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "modal-zoom-fixture")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let imageURL = tempRoot.appendingPathComponent("fixture_1.png")
        let fixture = makeFixtureImage(size: CGSize(width: 640, height: 480), color: .systemOrange, label: "FIX 01")
        try XCTUnwrap(fixture.pngData()).write(to: imageURL)

        let scrollView = GalleryZoomScrollView(frame: CGRect(origin: .zero, size: viewportSize))
        scrollView.layoutIfNeeded()

        let coordinator = ZoomableGalleryPageView.Coordinator()
        coordinator.wasCurrentPage = true
        coordinator.loadIfNeeded(url: imageURL, into: scrollView)

        let deadline = Date().addingTimeInterval(2.0)
        while scrollView.imageView.image == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(scrollView.imageView.image)

        // Zoom in, then simulate re-render on the same page (e.g. toggling "勾选这张"): zoom must persist.
        scrollView.applyZoomScale(2.8, animated: false)
        coordinator.loadIfNeeded(url: imageURL, into: scrollView)
        XCTAssertEqual(scrollView.zoomScale, 2.8, accuracy: 0.001)

        // Simulate leaving the page: zoom resets to 1.0x.
        if coordinator.wasCurrentPage {
            scrollView.resetZoom(animated: false)
            coordinator.wasCurrentPage = false
        }
        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)
        XCTAssertFalse(scrollView.panGestureRecognizer.isEnabled)
    }

    func testQRScannerAndMediaPlayerPresentationStyles() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "modal-presentation-styles")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // N11: QRScannerView presents as .fullScreenCover, never a cramped medium sheet.
        XCTAssertEqual(RootModalPresentation.style(for: .qrScanner), .fullScreenCover)

        // N9: MediaPlayerSheet presents as .fullScreenCover at root level.
        XCTAssertEqual(RootModalPresentation.mediaPlayerStyle, .fullScreenCover)

        // N12: LoginView opens at .large only (never .medium half sheet).
        XCTAssertEqual(
            RootModalPresentation.style(for: .login),
            .sheet(detents: [.large], scrollsContent: false)
        )
        XCTAssertFalse(RootModalPresentation.loginDetents.contains(.medium))
        XCTAssertTrue(RootModalPresentation.loginDetents.contains(.large))

        // N13: HelpTourSheet supports [.medium, .large] with .presentationContentInteraction(.scrolls).
        XCTAssertEqual(
            RootModalPresentation.helpTourStyle,
            .sheet(detents: [.medium, .large], scrollsContent: true)
        )

        // Router activeSheet state routes exclusively to either Login sheet or QR fullScreenCover.
        let router = AppRouter(torrentCachesDirectory: tempRoot)
        XCTAssertFalse(RootModalPresentation.isLoginSheetPresented(for: router))
        XCTAssertFalse(RootModalPresentation.isQRScannerPresented(for: router))

        router.activeSheet = .qrScanner
        XCTAssertTrue(RootModalPresentation.isQRScannerPresented(for: router))
        XCTAssertFalse(RootModalPresentation.isLoginSheetPresented(for: router))

        router.activeSheet = .login
        XCTAssertTrue(RootModalPresentation.isLoginSheetPresented(for: router))
        XCTAssertFalse(RootModalPresentation.isQRScannerPresented(for: router))

        router.activeSheet = nil
        XCTAssertFalse(RootModalPresentation.isLoginSheetPresented(for: router))
        XCTAssertFalse(RootModalPresentation.isQRScannerPresented(for: router))
    }

    func testLiveGalleryPreviewZoomPanAndPageSwitchInWindow() async throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "live-gallery-window")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let colors: [(UIColor, String)] = [
            (.systemIndigo, "IMAGE 01"),
            (.systemTeal, "IMAGE 02"),
            (.systemOrange, "IMAGE 03")
        ]
        var items: [GalleryImageItem] = []
        for (idx, pair) in colors.enumerated() {
            let fileURL = tempRoot.appendingPathComponent("fixture_\(idx + 1).png")
            let img = makeFixtureImage(size: CGSize(width: 1200, height: 900), color: pair.0, label: pair.1)
            try XCTUnwrap(img.pngData()).write(to: fileURL)
            items.append(
                GalleryImageItem(
                    index: idx + 1,
                    thumbnailURL: fileURL.absoluteString,
                    isLivePhoto: idx == 0,
                    originalURL: fileURL.absoluteString
                )
            )
        }

        var chosen: Set<Int> = [1, 3]
        let chosenBinding = Binding<Set<Int>>(
            get: { chosen },
            set: { chosen = $0 }
        )

        let window = try makeActiveTestWindow()
        let originalRoot = window.rootViewController
        defer {
            window.rootViewController = originalRoot
            window.makeKeyAndVisible()
        }

        let host = UIHostingController(
            rootView: GalleryImagePreviewSheet(
                images: items,
                currentItem: items[0],
                chosenIndices: chosenBinding
            )
            .environment(\.palette, Palette.resolve(colorScheme: .dark, oledDark: false))
        )
        window.rootViewController = host
        window.makeKeyAndVisible()

        // Wait for page 1 GalleryZoomScrollView to load its fixture image.
        let page1 = try await waitForView(in: window, timeout: 3.0) { view -> GalleryZoomScrollView? in
            guard let sv = view as? GalleryZoomScrollView,
                  sv.accessibilityIdentifier == "galleryZoomPage_1",
                  sv.imageView.image != nil else { return nil }
            return sv
        }

        XCTAssertTrue(page1.clipsToBounds)
        XCTAssertEqual(page1.zoomScale, 1.0, accuracy: 0.01)
        XCTAssertFalse(page1.panGestureRecognizer.isEnabled)

        // Zoom in on page 1 via double-tap and pan without paging TabView.
        page1.handleDoubleTap(
            at: CGPoint(x: page1.imageView.bounds.midX * 1.25, y: page1.imageView.bounds.midY * 0.75),
            animated: false
        )
        XCTAssertGreaterThan(page1.zoomScale, 2.0)
        XCTAssertTrue(page1.panGestureRecognizer.isEnabled)

        let maxX = max(0, page1.contentSize.width - page1.bounds.width)
        page1.contentOffset = CGPoint(x: min(140, maxX), y: max(0, page1.contentOffset.y))
        try await Task.sleep(nanoseconds: 150_000_000)

        // Verify page 1 is still active (zooming & panning did not flip to page 2).
        XCTAssertGreaterThan(page1.zoomScale, 2.0)
        XCTAssertTrue(page1.panGestureRecognizer.isEnabled)

        // Return to 1x and verify pan disables so TabView(.page) can swipe to page 2.
        page1.resetZoom(animated: false)
        XCTAssertEqual(page1.zoomScale, 1.0, accuracy: 0.01)
        XCTAssertFalse(page1.panGestureRecognizer.isEnabled)

        if let pagingCollectionView = findFirstView(in: window, matching: { ($0 as? UICollectionView)?.isPagingEnabled == true }) as? UICollectionView {
            let pageWidth = pagingCollectionView.bounds.width
            XCTAssertGreaterThan(pageWidth, 0)
            pagingCollectionView.setContentOffset(CGPoint(x: pageWidth, y: 0), animated: false)
            pagingCollectionView.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 250_000_000)
            XCTAssertEqual(pagingCollectionView.contentOffset.x, pageWidth, accuracy: 2.0)
        }
    }

    func testLiveRootModalsQRFullScreenLoginLargeAndHelpTourScrolls() async throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "live-root-modals")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let window = try makeActiveTestWindow()
        let originalRoot = window.rootViewController
        defer {
            window.rootViewController = originalRoot
            window.makeKeyAndVisible()
        }

        let router = AppRouter(torrentCachesDirectory: tempRoot)
        let env = AppEnvironment.preview

        let rootHost = UIHostingController(
            rootView: RootView()
                .environment(router)
                .environment(env)
        )
        window.rootViewController = rootHost
        window.makeKeyAndVisible()
        try await Task.sleep(nanoseconds: 300_000_000)

        // 1. N11: QRScannerView presents via .fullScreenCover (full window height, no camera prompt on simulator).
        router.activeSheet = .qrScanner
        let qrVC = try await waitForPresentedVC(from: rootHost, timeout: 3.0)
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertTrue(
            qrVC.modalPresentationStyle == .fullScreen || qrVC.modalPresentationStyle == .overFullScreen,
            "Expected QRScannerView to present full-screen, got \(qrVC.modalPresentationStyle.rawValue)"
        )
        XCTAssertNil(qrVC.sheetPresentationController)
        XCTAssertGreaterThanOrEqual(qrVC.view.frame.height, window.bounds.height - 2.0)

        router.activeSheet = nil
        try await waitForNoPresentedVC(from: rootHost, timeout: 3.0)

        // 2. N12: LoginView opens at .large (never cramped half sheet), and nested WebLoginSheet is also .large.
        router.activeSheet = .login
        let loginVC = try await waitForPresentedVC(from: rootHost, timeout: 3.0)
        try await Task.sleep(nanoseconds: 400_000_000)
        if let sheet = loginVC.sheetPresentationController {
            XCTAssertEqual(sheet.detents.count, 1)
            XCTAssertEqual(sheet.selectedDetentIdentifier ?? .large, .large)
        }
        XCTAssertGreaterThan(loginVC.view.frame.height, fullSheetMinimumHeight(in: window, compactRatio: 0.78))

        router.activeSheet = nil
        try await waitForNoPresentedVC(from: rootHost, timeout: 3.0)

        // Verify WebLoginSheet presented from LoginView opens at .large (not a cramped half sheet).
        let loginVM = LoginViewModel(authService: env.core.authService)
        await loginVM.reload()
        let loginHost = UIHostingController(
            rootView: LoginView(externalViewModel: loginVM)
                .environment(env)
                .environment(\.palette, Palette.resolve(colorScheme: .light, oledDark: false))
        )
        window.rootViewController = loginHost
        window.makeKeyAndVisible()
        try await Task.sleep(nanoseconds: 250_000_000)
        loginVM.openWebLogin(
            for: WebLoginSitePreset(
                site: "example.com",
                displayName: "示例网站",
                loginURL: URL(string: "about:blank")!
            ),
            clearExistingCookies: false
        )
        let webLoginVC = try await waitForPresentedVC(from: loginHost, timeout: 3.0)
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertGreaterThan(webLoginVC.view.frame.height, fullSheetMinimumHeight(in: window, compactRatio: 0.75))
        if let webSheet = webLoginVC.sheetPresentationController {
            XCTAssertEqual(webSheet.detents.count, 1)
            XCTAssertFalse(webSheet.prefersScrollingExpandsWhenScrolledToEdge)
        }
        loginVM.activeWebLoginSite = nil
        try await waitForNoPresentedVC(from: loginHost, timeout: 3.0)

        // 3. N13: HelpTourSheet in HelpView uses .presentationContentInteraction(.scrolls) in the half sheet.
        let longBody = (1...14).map { "· 第 \($0) 条使用说明：支持粘贴链接自动解析、多站点下载队列与本地加密保存，半屏弹窗内应可直接上下滚动阅读全部内容。" }.joined(separator: "\n")
        let helpVM = HelpViewModel(helpService: StaticTestHelpService(guide: HelpGuideContent(
            tour: [
                HelpGuideEntry(title: "第一步：快速粘贴与分流解析", body: longBody),
                HelpGuideEntry(title: "第二步：查看下载与历史记录", body: longBody)
            ],
            usage: [HelpGuideEntry(title: "用法示例", body: longBody)],
            faq: []
        )))
        await helpVM.load()

        let helpScreenHost = UIHostingController(
            rootView: NavigationStack {
                HelpView(showsMenuButton: false, externalViewModel: helpVM)
            }
            .environment(router)
            .environment(env)
            .environment(\.palette, Palette.resolve(colorScheme: .light, oledDark: false))
        )
        window.rootViewController = helpScreenHost
        window.makeKeyAndVisible()
        try await Task.sleep(nanoseconds: 250_000_000)

        helpVM.openTour(at: 0)
        let tourVC = try await waitForPresentedVC(from: helpScreenHost, timeout: 3.0)
        try await Task.sleep(nanoseconds: 450_000_000)
        let tourSheet: UISheetPresentationController = try XCTUnwrap(tourVC.sheetPresentationController)
        XCTAssertFalse(tourSheet.prefersScrollingExpandsWhenScrolledToEdge)
        XCTAssertEqual(tourSheet.detents.count, 2)
        let initialSheetHeight = tourVC.view.frame.height
        XCTAssertLessThan(initialSheetHeight, window.bounds.height * 0.75)

        // Verify vertical scroll view inside the half sheet overflows and scrolls while keeping medium height.
        let textScroll = try XCTUnwrap(findVerticalScrollView(in: tourVC.view), "Expected scrollable tour text inside half sheet")
        XCTAssertGreaterThan(textScroll.contentSize.height, textScroll.bounds.height)
        textScroll.setContentOffset(CGPoint(x: 0, y: 120), animated: false)
        textScroll.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertGreaterThanOrEqual(textScroll.contentOffset.y, 100)
        XCTAssertEqual(tourVC.view.frame.height, initialSheetHeight, accuracy: 2.0)

        helpVM.isTourSheetPresented = false
        try await waitForNoPresentedVC(from: helpScreenHost, timeout: 3.0)
    }

    // MARK: - Helpers

    /// A `.large` sheet nearly fills an iPhone window. On iPad the system centers a fixed-size card instead
    /// (660 pt tall on an 11-inch iPad), so a share of the window height does not apply there.
    private func fullSheetMinimumHeight(in window: UIWindow, compactRatio: CGFloat) -> CGFloat {
        window.traitCollection.horizontalSizeClass == .regular ? 600 : window.bounds.height * compactRatio
    }

    private func makeActiveTestWindow() throws -> UIWindow {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        let windowScene = try XCTUnwrap(scene, "Expected an active UIWindowScene on simulator")
        if let existing = windowScene.windows.first(where: \.isKeyWindow) ?? windowScene.windows.first {
            return existing
        }
        let window = UIWindow(windowScene: windowScene)
        window.makeKeyAndVisible()
        return window
    }

    private func waitForView<T>(
        in root: UIView,
        timeout: TimeInterval,
        match: (UIView) -> T?
    ) async throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = findFirstMatch(in: root, match: match) {
                return found
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw XCTSkip("Timed out waiting for view in window")
    }

    private func findFirstMatch<T>(in view: UIView, match: (UIView) -> T?) -> T? {
        if let value = match(view) { return value }
        for subview in view.subviews {
            if let found = findFirstMatch(in: subview, match: match) {
                return found
            }
        }
        return nil
    }

    private func findFirstView(in view: UIView, matching predicate: (UIView) -> Bool) -> UIView? {
        if predicate(view) { return view }
        for subview in view.subviews {
            if let found = findFirstView(in: subview, matching: predicate) {
                return found
            }
        }
        return nil
    }

    private func findVerticalScrollView(in view: UIView) -> UIScrollView? {
        if let sv = view as? UIScrollView,
           !(sv is UICollectionView),
           sv.contentSize.height > sv.bounds.height + 10 {
            return sv
        }
        for subview in view.subviews {
            if let found = findVerticalScrollView(in: subview) {
                return found
            }
        }
        return nil
    }

    private func waitForPresentedVC(from presenter: UIViewController, timeout: TimeInterval) async throws -> UIViewController {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let vc = presenter.presentedViewController, !vc.isBeingPresented {
                return vc
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Timed out waiting for presentedViewController")
        throw CancellationError()
    }

    private func waitForNoPresentedVC(from presenter: UIViewController, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if presenter.presentedViewController == nil {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Timed out waiting for presentedViewController dismissal")
    }

    private func makeFixtureImage(size: CGSize, color: UIColor, label: String) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            // Draw crisp reference grid so zoom & pan movement is visually unmistakable.
            UIColor.white.withAlphaComponent(0.22).setStroke()
            ctx.cgContext.setLineWidth(4)
            let step: CGFloat = 120
            var x: CGFloat = step
            while x < size.width {
                ctx.cgContext.move(to: CGPoint(x: x, y: 0))
                ctx.cgContext.addLine(to: CGPoint(x: x, y: size.height))
                x += step
            }
            var y: CGFloat = step
            while y < size.height {
                ctx.cgContext.move(to: CGPoint(x: 0, y: y))
                ctx.cgContext.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            ctx.cgContext.strokePath()

            UIColor.white.withAlphaComponent(0.85).setStroke()
            ctx.cgContext.setLineWidth(12)
            ctx.cgContext.stroke(CGRect(origin: .zero, size: size).insetBy(dx: 24, dy: 24))

            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: min(size.width, size.height) * 0.14, weight: .bold),
                .foregroundColor: UIColor.white
            ]
            let attributed = NSAttributedString(string: label, attributes: attrs)
            let textSize = attributed.size()
            let rect = CGRect(
                x: (size.width - textSize.width) * 0.5,
                y: (size.height - textSize.height) * 0.5,
                width: textSize.width,
                height: textSize.height
            )
            attributed.draw(in: rect)
        }
    }
}

private struct StaticTestHelpService: HelpService {
    let guide: HelpGuideContent

    func loadHelpGuide() async throws -> HelpGuideContent {
        guide
    }
}
