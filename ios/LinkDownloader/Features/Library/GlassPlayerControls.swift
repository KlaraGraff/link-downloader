import AVKit
import Combine
import SwiftUI

/// SwiftUI cancels the previous sleep whenever the ticket changes. Reject a
/// stale completion as well, in case an interaction arrived as sleep ended.
struct PlayerControlVisibility {
    enum Hold: Hashable { case scrub, menu, routePicker, voiceOver }

    private(set) var visible = true
    private(set) var status: AVPlayer.TimeControlStatus = .paused
    private(set) var ticket: UUID?
    private var holds: Set<Hold> = []

    private var canHide: Bool { status == .playing && holds.isEmpty }

    mutating func playbackChanged(_ value: AVPlayer.TimeControlStatus) {
        guard value != status else { return }
        status = value
        reveal()
    }

    mutating func hold(_ reason: Hold, active: Bool) {
        guard holds.contains(reason) != active else { return }
        if active { holds.insert(reason) } else { holds.remove(reason) }
        reveal()
    }

    mutating func reveal() {
        visible = true
        ticket = canHide ? UUID() : nil
    }

    mutating func toggle() {
        if visible && canHide {
            visible = false
            ticket = nil
        } else {
            reveal()
        }
    }

    mutating func rotated() {
        if visible { reveal() }
    }

    mutating func expire(_ id: UUID) {
        guard ticket == id else { return }
        visible = false
        ticket = nil
    }
}

struct GlassPlayerControls: View {
    let player: AVPlayer
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var visibility = PlayerControlVisibility()
    @State private var showSpeeds = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { visibility.toggle() }
                    .accessibilityHidden(true)
                if visibility.visible {
                    controls
                        .padding(.horizontal, 16)
                        .padding(.vertical, 16)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: visibility.visible)
            .onChange(of: geometry.size) { visibility.rotated() }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .environment(\.colorScheme, .dark)
        .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) {
            visibility.playbackChanged($0)
        }
        // Keep all controls reachable even while VoiceOver moves between them.
        .onChange(of: voiceOver, initial: true) { visibility.hold(.voiceOver, active: voiceOver) }
        .onChange(of: showSpeeds) { visibility.hold(.menu, active: showSpeeds) }
        .task(id: visibility.ticket) { [ticket = visibility.ticket] in
            guard let ticket else { return }
            do {
                try await Task.sleep(for: .milliseconds(3600))
                visibility.expire(ticket)
            } catch { return }
        }
    }

    private var controls: some View {
        ZStack {
            VStack {
                HStack {
                    control("xmark", "关闭", "close") { dismiss() }
                    Spacer()
                    PlayerRoutePicker { visibility.hold(.routePicker, active: $0) }
                        .frame(width: 48, height: 48)
                        .playerGlass(Circle())
                }
                Spacer()
                HStack(spacing: 12) {
                    PlayerProgress(player: player) { visibility.hold(.scrub, active: $0) }
                    control("ellipsis", "更多", "more") { showSpeeds = true }
                        .confirmationDialog("播放速度", isPresented: $showSpeeds, titleVisibility: .visible) {
                            ForEach([Float(0.5), 1, 1.25, 1.5, 2], id: \.self) { speed in
                                Button(String(format: "%g×", speed)) {
                                    player.defaultRate = speed
                                    if player.rate != 0 { player.rate = speed }
                                }
                            }
                        }
                }
            }
            HStack(spacing: 32) {
                control("gobackward.10", "后退 10 秒", "back", size: 58) { skip(-10) }
                let paused = visibility.status == .paused
                control(paused ? "play.fill" : "pause.fill", paused ? "播放" : "暂停", "playPause", size: 80) {
                    if paused {
                        if let duration = player.currentItem?.duration, player.currentTime() >= duration {
                            player.seek(to: .zero)
                        }
                        player.play()
                    } else {
                        player.pause()
                    }
                }
                control("goforward.10", "前进 10 秒", "forward", size: 58) { skip(10) }
            }
        }
        .buttonStyle(.plain)
    }

    private func control(_ symbol: String, _ label: LocalizedStringKey, _ id: String,
                         size: CGFloat = 48, action: @escaping () -> Void) -> some View {
        Button {
            visibility.reveal()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size * 0.38, weight: .semibold))
                .frame(width: size, height: size)
                .contentShape(Circle())
                .playerGlass(Circle())
        }
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier("mediaPlayer." + id)
    }

    private func skip(_ delta: Double) {
        let seconds = player.currentTime().seconds + delta
        guard seconds.isFinite, let duration = player.currentItem?.duration.seconds, duration.isFinite else { return }
        player.seek(to: CMTime(seconds: min(duration, max(0, seconds)), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

private extension View {
    @ViewBuilder
    func playerGlass<S: Shape>(_ shape: S) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }
}

private struct PlayerProgress: View {
    let player: AVPlayer
    let editing: (Bool) -> Void
    @State private var duration = 0.0
    @State private var seconds = 0.0
    @State private var dragging = false

    var body: some View {
        HStack(spacing: 10) {
            Text(verbatim: time(seconds))
                .accessibilityIdentifier("mediaPlayer.elapsed")
            Slider(value: Binding(get: { seconds }, set: { value in
                seconds = value
                // Accessibility adjustments can arrive without a drag.
                if !dragging { seek() }
            }), in: 0...(duration > 0 ? duration : 1), onEditingChanged: { active in
                dragging = active
                editing(active)
                if !active { seek() }
            })
            .disabled(duration == 0)
            .accessibilityLabel("播放进度")
            .accessibilityIdentifier("mediaPlayer.progress")
            Text(verbatim: "−" + time(duration - seconds))
        }
        .font(.footnote.monospacedDigit())
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(height: 48)
        .playerGlass(Capsule())
        // This view only exists while the controls are visible. Sample at
        // wall-clock cadence so faster playback can't increase UI work.
        .task {
            while !Task.isCancelled {
                if !dragging, let length = player.currentItem?.duration.seconds, length.isFinite, length > 0 {
                    duration = length
                    let position = player.currentTime().seconds
                    if position.isFinite { seconds = min(length, max(0, position)) }
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    private func seek() {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func time(_ value: Double) -> String {
        Duration.seconds(value.rounded(.down)).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

private struct PlayerRoutePicker: UIViewRepresentable {
    let presenting: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(presenting) }

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.delegate = context.coordinator
        picker.prioritizesVideoDevices = true
        picker.tintColor = .white
        return picker
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}

    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        let presenting: (Bool) -> Void
        init(_ presenting: @escaping (Bool) -> Void) { self.presenting = presenting }

        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            presenting(true)
        }

        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            presenting(false)
        }
    }
}
