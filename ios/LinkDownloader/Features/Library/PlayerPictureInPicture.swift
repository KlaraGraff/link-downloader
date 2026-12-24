import AVKit
import os
import UIKit

/// Picture in picture for the glass player. With system controls off AVKit offers no button, so this
/// drives the public `AVPictureInPictureController` from a second layer on the same player. The layer
/// sits in the content overlay, exactly over AVKit's own picture and under the comments.
@MainActor
final class PlayerPictureInPicture: NSObject, @preconcurrency AVPictureInPictureControllerDelegate {
    enum Change {
        case started, stopped
        /// The reason goes to the log only.
        case failed(String)
    }

    private final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
    }

    private let view = LayerView()
    private var controller: AVPictureInPictureController?
    private let changed: (Change) -> Void

    var isPossible: Bool { controller?.isPictureInPicturePossible == true }

    /// Nil where the device has no picture in picture.
    init?(player: AVPlayer, host: UIView, changed: @escaping (Change) -> Void) {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let layer = view.layer as? AVPlayerLayer else { return nil }
        self.changed = changed
        super.init()
        // Off the main thread: this talks to the system audio service.
        Task.detached(priority: .userInitiated) { PlayerPictureInPicture.configureAudio() }
        layer.player = player
        layer.videoGravity = .resizeAspect
        view.isUserInteractionEnabled = false
        view.frame = host.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.insertSubview(view, at: 0)
        controller = AVPictureInPictureController(playerLayer: layer)
        controller?.delegate = self
        // Swiping home keeps playing in a window, as the system controls did.
        controller?.canStartPictureInPictureAutomaticallyFromInline = true
    }

    /// Picture in picture needs this category, and also `audio` in `UIBackgroundModes`, which the app does
    /// not declare yet. It makes videos ignore the silent switch, so it must not run with the feature off.
    /// `AVPlayer` activates the session itself when it starts playing.
    nonisolated static func configureAudio() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        } catch {
            Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "Player")
                .error("Audio category failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func start() {
        // The menu was built earlier; AVKit ignores a start that is no longer possible, without an error.
        guard isPossible else { return changed(.failed("not possible now")) }
        controller?.startPictureInPicture()
    }

    func stop() {
        controller?.stopPictureInPicture()
        controller = nil
        view.removeFromSuperview()
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        changed(.started)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        changed(.stopped)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        changed(.failed(error.localizedDescription))
    }

    // The player stays presented behind the window, so there is nothing to rebuild.
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
                                    completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}
