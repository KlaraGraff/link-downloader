import AVKit
import UIKit

/// Picture in picture for the glass player. With system controls off AVKit offers no button, so this
/// drives the public `AVPictureInPictureController` from a second layer on the same player. The layer
/// sits in the content overlay, exactly over AVKit's own picture and under the comments.
@MainActor
final class PlayerPictureInPicture: NSObject, @preconcurrency AVPictureInPictureControllerDelegate {
    private final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
    }

    private let view = LayerView()
    private var controller: AVPictureInPictureController?
    private let changed: (Bool) -> Void

    var isPossible: Bool { controller?.isPictureInPicturePossible == true }

    /// Nil where the device has no picture in picture.
    init?(player: AVPlayer, host: UIView, changed: @escaping (Bool) -> Void) {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let layer = view.layer as? AVPlayerLayer else { return nil }
        self.changed = changed
        super.init()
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

    func start() { controller?.startPictureInPicture() }

    func stop() {
        controller?.stopPictureInPicture()
        controller = nil
        view.removeFromSuperview()
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        changed(true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        changed(false)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        changed(false)
    }

    // The player stays presented behind the window, so there is nothing to rebuild.
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
                                    completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}
