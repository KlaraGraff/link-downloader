import AVFoundation
import SwiftUI

struct PlaybackPositions {
    let defaults: UserDefaults
    private let name = "player.positions"
    private var entries: [String: [String: Double]] {
        defaults.dictionary(forKey: name) as? [String: [String: Double]] ?? [:]
    }

    static func shouldSave(_ seconds: Double, duration: Double) -> Bool {
        duration.isFinite && seconds >= 5 && seconds <= duration * 0.95
    }

    func position(for key: String) -> Double? { entries[key]?["seconds"] }

    func save(_ seconds: Double, duration: Double, for key: String, now: Date = Date()) {
        var values = entries
        if Self.shouldSave(seconds, duration: duration) {
            values[key] = ["seconds": seconds, "duration": duration, "updatedAt": now.timeIntervalSince1970]
        } else {
            values[key] = nil
        }
        if values.count > 500, let oldest = values.min(by: {
            ($0.value["updatedAt"] ?? 0) < ($1.value["updatedAt"] ?? 0)
        }) {
            values[oldest.key] = nil
        }
        defaults.set(values, forKey: name)
    }
}

@MainActor
@Observable
final class PlaybackResume {
    private let positions: PlaybackPositions

    init(defaults: UserDefaults = .standard) {
        positions = PlaybackPositions(defaults: defaults)
    }
    /// The video being tracked. Late callbacks from an earlier one must not write under this one's key.
    @ObservationIgnored private weak var player: AVPlayer?
    private var token: Any?
    private var status: NSKeyValueObservation?
    private var control: NSKeyValueObservation?
    private var sample = 0.0
    private var key: String?
    var hint: String?

    func start(_ player: AVPlayer, target: MediaPlayerTarget,
               inWindow: @escaping @MainActor () -> Bool = { false }) {
        if let old = self.player { stop(old) }
        guard let item = player.currentItem else { return }
        self.player = player
        player.isMuted = LinkDownloaderApp.isUITestIsolated
        status = item.observe(\.status, options: [.initial, .new]) { [weak self, weak player] item, _ in
            guard item.status == .readyToPlay else { return }
            Task { @MainActor in
                guard let self, let player, self.player === player, self.status != nil else { return }
                self.status = nil
                let key = target.positionKey
                if let seconds = self.positions.position(for: key),
                   PlaybackPositions.shouldSave(seconds, duration: item.duration.seconds) {
                    let time = CMTime(seconds: seconds - 2, preferredTimescale: 600)
                    let finished = await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                    guard self.player === player else { return }
                    if finished {
                        self.hint = Duration.seconds(seconds - 2).formatted(.time(pattern: .minuteSecond))
                    }
                }
                self.key = key
                player.play()
            }
        }
        token = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 1),
                                               queue: .main) { [weak self, weak player] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sample = time.seconds
                // iOS can end the app while the small window plays, with no pause or background event.
                if inWindow() { self.save(player) }
            }
        }
        control = player.observe(\.timeControlStatus) { [weak self, weak player] _, _ in
            Task { @MainActor in
                guard player?.timeControlStatus == .paused else { return }
                self?.save(player)
            }
        }
    }

    func restart(_ player: AVPlayer) async {
        hint = nil
        _ = await player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        save(player)
    }

    func sceneChanged(_ phase: ScenePhase, player: AVPlayer?) {
        if phase == .background { save(player) }
    }

    private func save(_ player: AVPlayer?) {
        guard let key, let player, player === self.player, let duration = player.currentItem?.duration.seconds,
              duration.isFinite, duration > 0 else { return }
        let current = player.currentTime().seconds
        positions.save(current.isFinite ? current : sample, duration: duration, for: key)
    }

    func stop(_ player: AVPlayer?) {
        save(player)
        if let token { player?.removeTimeObserver(token) }
        token = nil
        self.player = nil
        key = nil
        status = nil
        control = nil
        hint = nil
        player?.pause()
    }
}

struct ResumeHint: View {
    let time: String
    let restart: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Text("Resuming from \(time) ·")
            Button("Start over", action: restart)
                .accessibilityIdentifier("mediaPlayer.restart")
        }
        .playerHint()
    }
}

extension View {
    /// The short messages at the top of the player.
    func playerHint() -> some View {
        font(.subheadline)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .padding(.top, 62)
    }
}
