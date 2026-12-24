import AVKit
import CoreKit
import SwiftUI
import XCTest
@testable import LinkDownloader

/// The iPhone simulator has no picture in picture, so the tests that need the real one skip there.
/// The iPad simulator runs them all.
@MainActor
final class PlayerPictureInPictureTests: XCTestCase {
    private var root: URL!
    private var window: UIWindow?
    private var overlay: DanmakuOverlayView?

    override func setUp() async throws {
        root = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "pip")
    }

    override func tearDown() async throws {
        overlay?.stop()
        overlay = nil
        window?.isHidden = true
        window = nil
        try? FileManager.default.removeItem(at: root)
    }

    func testOffAddsNoLayerAndLeavesTheAudioCategory() async throws {
        try await withAmbientAudio { session in
            let (controls, host) = try install(pictureInPicture: false)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertNil(controls.pictureInPicture)
            XCTAssertEqual(videoLayers(host), 0)
            XCTAssertEqual(session.category, .ambient)
        }
    }

    func testOnAddsOneLayerAndClosingRemovesIt() async throws {
        try requirePictureInPicture()
        try await withAmbientAudio { session in
            let (controls, host) = try install(pictureInPicture: true)
            XCTAssertNotNil(controls.pictureInPicture)
            XCTAssertEqual(videoLayers(host), 1)
            try await eventually { session.category == .playback }
            controls.pip = true
            overlay?.stop()
            XCTAssertNil(controls.pictureInPicture)
            XCTAssertEqual(videoLayers(host), 0)
        }
    }

    func testDelegateReportsStartStopAndFailure() throws {
        try requirePictureInPicture()
        var changes: [String] = []
        let pip = try XCTUnwrap(PlayerPictureInPicture(player: AVPlayer(), host: UIView()) { changes.append("\($0)") })
        defer { pip.stop() }
        let system = try XCTUnwrap(AVPictureInPictureController(playerLayer: AVPlayerLayer(player: AVPlayer())))
        pip.pictureInPictureControllerWillStartPictureInPicture(system)
        pip.pictureInPictureControllerDidStopPictureInPicture(system)
        pip.pictureInPictureController(system, failedToStartPictureInPictureWithError: Self.failure)
        pip.start() // nothing to show yet, so it cannot start
        XCTAssertEqual(changes, ["started", "stopped", "failed(\"no window\")", "failed(\"not possible now\")"])
    }

    /// Both kinds of controls report through the same place; the system ones can be driven on any device.
    func testStartStopAndFailureHideAndRestoreControlsAndDanmaku() async throws {
        let video = root.appendingPathComponent("silent.mp4")
        try await MP4MergerWiringTests.writeSyntheticH264Video(to: video, durationSeconds: 10)
        let paths = StoragePaths.temporary(root: root)
        let lookup = DanmakuFileLookup(paths: paths, saver: NativeMediaSaver(paths: paths))
        let folder = paths.documentsCategoryDir(.danmaku)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let xml = folder.appendingPathComponent("silent.xml")
        try Data(#"<i><d p="0,5,25,16777215">fixed</d><d p="1,1,25,16777215">moving</d></i>"#.utf8).write(to: xml)
        try lookup.associate(xml: xml, with: video.absoluteString)

        let (controls, _) = try install(pictureInPicture: false, video: video, lookup: lookup)
        let overlay = try XCTUnwrap(overlay)
        let system = AVPlayerViewController()
        try await eventually { controls.available && !overlay.isHidden } // comments loaded and showing

        overlay.playerViewControllerWillStartPictureInPicture(system)
        XCTAssertTrue(controls.pip)
        XCTAssertTrue(overlay.isHidden)
        overlay.playerViewControllerDidStopPictureInPicture(system)
        XCTAssertFalse(controls.pip)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertFalse(controls.pipFailed)

        // Fails right after it said it would start.
        overlay.playerViewControllerWillStartPictureInPicture(system)
        overlay.playerViewController(system, failedToStartPictureInPictureWithError: Self.failure)
        XCTAssertFalse(controls.pip)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertTrue(controls.pipFailed)
        overlay.playerViewControllerDidStopPictureInPicture(system)
        XCTAssertTrue(controls.pipFailed, "a late stop must not take the message away")
        overlay.playerViewControllerWillStartPictureInPicture(system)
        XCTAssertFalse(controls.pipFailed)
    }

    func testFailureMessageScreenshot() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let window = UIWindow(windowScene: scene)
            window.overrideUserInterfaceStyle = style
            window.rootViewController = UIHostingController(rootView: ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()
                Text("Could not start Picture in Picture").playerHint().frame(maxWidth: .infinity)
            })
            window.isHidden = false
            defer { window.isHidden = true }
            try await Task.sleep(for: .milliseconds(300))
            let image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "pip-failed-\(style == .dark ? "dark" : "light").png"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    // MARK: - Helpers

    private static let failure = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "no window"])

    private func requirePictureInPicture() throws {
        try XCTSkipUnless(AVPictureInPictureController.isPictureInPictureSupported(), "This simulator has no picture in picture")
    }

    private func videoLayers(_ host: UIView) -> Int {
        host.subviews.filter { $0.layer is AVPlayerLayer }.count
    }

    private func withAmbientAudio(_ body: (AVAudioSession) async throws -> Void) async throws {
        let session = AVAudioSession.sharedInstance()
        let (category, mode) = (session.category, session.mode)
        defer { try? session.setCategory(category, mode: mode) }
        try session.setCategory(.ambient, mode: .default)
        try await body(session)
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }

    /// The glass player as `SystemVideoPlayer` sets it up, in a real window.
    private func install(pictureInPicture: Bool, video: URL? = nil,
                         lookup: DanmakuFileLookup? = nil) throws -> (DanmakuControls, UIView) {
        let url = video ?? root.appendingPathComponent("missing.mp4")
        let player = AVPlayerViewController()
        player.showsPlaybackControls = false
        player.player = AVPlayer(url: url)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = player
        window.isHidden = false
        self.window = window
        let controls = DanmakuControls()
        let overlay = DanmakuOverlayView(controls: controls)
        self.overlay = overlay
        overlay.install(on: player, target: MediaPlayerTarget(title: "Silent", source: .localFile(url)),
                        lookup: lookup ?? DanmakuFileLookup(directory: root) { name, _ in name },
                        pictureInPicture: pictureInPicture)
        return (controls, try XCTUnwrap(player.contentOverlayView))
    }
}
