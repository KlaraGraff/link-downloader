import AVFoundation
import SwiftUI
import UIKit

/// What the "..." menu offers. Pure, so every availability case can be tested.
struct PlayerMenuContent: Equatable {
    enum Item: Equatable { case showDanmaku, danmakuSettings, speed, subtitles, audio, pictureInPicture }
    let groups: [[Item]]

    init(danmakuAvailable: Bool, subtitleChoices: Int, audioTracks: Int, pictureInPicture: Bool) {
        let danmaku: [Item] = danmakuAvailable ? [.showDanmaku, .danmakuSettings] : []
        var playback: [Item] = [.speed]
        if subtitleChoices > 0 { playback.append(.subtitles) }
        // A single audio track is not a choice.
        if audioTracks > 1 { playback.append(.audio) }
        if pictureInPicture { playback.append(.pictureInPicture) }
        groups = [danmaku, playback].filter { !$0.isEmpty }
    }
}

/// Audio tracks and subtitles embedded in the file, which the system controls used to offer.
@MainActor
struct PlayerMediaOptions {
    private(set) var audio: AVMediaSelectionGroup?
    private(set) var legible: AVMediaSelectionGroup?

    var audioOptions: [AVMediaSelectionOption] { audio?.options ?? [] }
    var subtitleOptions: [AVMediaSelectionOption] {
        legible.map { $0.options.filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) } } ?? []
    }

    static func load(_ item: AVPlayerItem?) async -> PlayerMediaOptions {
        guard let asset = item?.asset else { return PlayerMediaOptions() }
        return PlayerMediaOptions(audio: try? await asset.loadMediaSelectionGroup(for: .audible),
                                  legible: try? await asset.loadMediaSelectionGroup(for: .legible))
    }
}

/// A real UIKit menu button: unlike SwiftUI `Menu`, it reports when the menu opens and closes,
/// which is what keeps the controls from fading underneath it.
struct PlayerMenuButton: UIViewRepresentable {
    let elements: () -> [UIMenuElement]
    let presenting: (Bool) -> Void

    func makeUIView(context: Context) -> Button {
        let button = Button(type: .custom)
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = String(localized: "更多")
        button.accessibilityIdentifier = "mediaPlayer.more"
        // Built on every opening, so checkmarks always show the current state.
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak button] completion in
            completion(button?.elements?() ?? [])
        }])
        return button
    }

    func updateUIView(_ button: Button, context: Context) {
        button.elements = elements
        button.presenting = presenting
    }

    static func dismantleUIView(_ button: Button, coordinator: ()) {
        button.presenting?(false)
    }

    final class Button: UIButton {
        var elements: (() -> [UIMenuElement])?
        var presenting: ((Bool) -> Void)?

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                             animator: UIContextMenuInteractionAnimating?) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            presenting?(true)
        }

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willEndFor configuration: UIContextMenuConfiguration,
                                             animator: UIContextMenuInteractionAnimating?) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            presenting?(false)
        }
    }
}
