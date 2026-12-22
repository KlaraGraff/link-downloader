import AVKit
import Combine
import SwiftUI

/// SwiftUI cancels the previous sleep whenever the ticket changes. Reject a
/// stale completion as well, in case an interaction arrived as sleep ended.
struct PlayerControlVisibility {
    enum Hold: Hashable { case scrub, menu, settings, routePicker, voiceOver }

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

/// The position a seek is heading to. `currentTime()` still reports the old one until the seek
/// lands, so skips and the progress thumb read this first.
struct PendingSeek {
    private(set) var target: Double?
    private var latest = 0

    mutating func begin(_ seconds: Double) -> Int {
        latest += 1
        target = seconds
        return latest
    }

    /// Nil until the duration is known.
    mutating func skip(by delta: Double, from current: Double, duration: Double) -> (seconds: Double, id: Int)? {
        let seconds = (target ?? current) + delta
        guard seconds.isFinite, duration.isFinite else { return nil }
        let clamped = min(duration, max(0, seconds))
        return (clamped, begin(clamped))
    }

    /// An older seek is reported as interrupted when a newer one starts; keep the newer target.
    mutating func finish(_ id: Int) {
        if id == latest { target = nil }
    }
}

@MainActor
private final class PlayerSeeker {
    private let player: AVPlayer
    private var pending = PendingSeek()

    init(_ player: AVPlayer) { self.player = player }

    var position: Double { pending.target ?? player.currentTime().seconds }

    func seek(to seconds: Double) {
        send(seconds, pending.begin(seconds))
    }

    func skip(_ delta: Double) {
        guard let duration = player.currentItem?.duration.seconds,
              let next = pending.skip(by: delta, from: player.currentTime().seconds, duration: duration) else { return }
        send(next.seconds, next.id)
    }

    private func send(_ seconds: Double, _ id: Int) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.pending.finish(id) }
        }
    }
}

struct GlassPlayerControls: View {
    let player: AVPlayer
    let danmaku: DanmakuControls
    let subtitles: SubtitleControls
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var visibility = PlayerControlVisibility()
    @State private var showSettings = false
    @State private var media = PlayerMediaOptions()
    @State private var seeker: PlayerSeeker

    init(player: AVPlayer, danmaku: DanmakuControls, subtitles: SubtitleControls) {
        self.player = player
        self.danmaku = danmaku
        self.subtitles = subtitles
        _seeker = State(initialValue: PlayerSeeker(player))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { visibility.toggle() }
                    .accessibilityHidden(true)
                if visibility.visible {
                    glassContainer {
                        controls
                            .padding(.horizontal, 16)
                            .padding(.vertical, 16)
                    }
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
        .onChange(of: showSettings) { visibility.hold(.settings, active: showSettings) }
        .task { media = await PlayerMediaOptions.load(player.currentItem) }
        .task(id: visibility.ticket) { [ticket = visibility.ticket] in
            guard let ticket else { return }
            do {
                try await Task.sleep(for: .milliseconds(3600))
                visibility.expire(ticket)
            } catch { return }
        }
        // Outside the dark, white-tinted environment above, so the form keeps system colours.
        .sheetHost(isPresented: $showSettings, danmaku: danmaku)
    }

    @ViewBuilder
    private func glassContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if #available(iOS 26, *) {
            // Spacing below the layout gaps, so neighbouring shapes do not merge.
            GlassEffectContainer(spacing: 4, content: content)
        } else {
            content()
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
                    PlayerProgress(player: player, seeker: seeker) { visibility.hold(.scrub, active: $0) }
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 48, height: 48)
                        .playerGlass(Circle())
                        .accessibilityHidden(true)
                        .overlay {
                            PlayerMenuButton(elements: menuElements) { visibility.hold(.menu, active: $0) }
                        }
                }
            }
            HStack(spacing: 32) {
                control("gobackward.10", "后退 10 秒", "back", size: 58) { seeker.skip(-10) }
                let paused = visibility.status == .paused
                let buffering = visibility.status == .waitingToPlayAtSpecifiedRate
                control(paused ? "play.fill" : "pause.fill", paused ? "播放" : "暂停", "playPause",
                        size: 80, busy: buffering) {
                    if paused {
                        if let duration = player.currentItem?.duration.seconds, seeker.position >= duration {
                            seeker.seek(to: 0)
                        }
                        player.play()
                    } else {
                        player.pause()
                    }
                }
                control("goforward.10", "前进 10 秒", "forward", size: 58) { seeker.skip(10) }
            }
        }
        .buttonStyle(.plain)
    }

    private func control(_ symbol: String, _ label: LocalizedStringKey, _ id: String,
                         size: CGFloat = 48, busy: Bool = false,
                         action: @escaping () -> Void) -> some View {
        Button {
            visibility.reveal()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size * 0.38, weight: .semibold))
                .opacity(busy ? 0 : 1)
                .frame(width: size, height: size)
                .overlay {
                    if busy {
                        ProgressView()
                            .controlSize(.large)
                            .accessibilityIdentifier("mediaPlayer.buffering")
                    }
                }
                .contentShape(Circle())
                .playerGlass(Circle())
        }
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier("mediaPlayer." + id)
    }

    private func menuElements() -> [UIMenuElement] {
        let subtitleCount = subtitles.tracks.count + media.subtitleOptions.count
        let content = PlayerMenuContent(danmakuAvailable: danmaku.available, subtitleChoices: subtitleCount,
                                        audioTracks: media.audioOptions.count,
                                        pictureInPicture: danmaku.pictureInPicture?.isPossible == true)
        return content.groups.map { group in
            UIMenu(options: .displayInline, children: group.map(menuElement))
        }
    }

    private func menuElement(_ item: PlayerMenuContent.Item) -> UIMenuElement {
        switch item {
        case .showDanmaku:
            return action(String(localized: "Show danmaku"), "danmaku.toggle", image: "text.bubble",
                          on: danmaku.options.enabled) { danmaku.options.enabled.toggle() }
        case .danmakuSettings:
            return action(String(localized: "Danmaku settings"), "danmaku.settings",
                          image: "slider.horizontal.3") { showSettings = true }
        case .speed:
            let choices = [Float(0.5), 1, 1.25, 1.5, 2].map { speed in
                action(String(format: "%g×", speed), "mediaPlayer.speed.\(speed)",
                       on: player.defaultRate == speed) {
                    player.defaultRate = speed
                    if player.rate != 0 { player.rate = speed }
                }
            }
            return submenu(String(localized: "Playback speed"), "gauge.with.needle", choices)
        case .subtitles:
            return submenu(String(localized: "Subtitles"), "captions.bubble", subtitleElements())
        case .audio:
            let selected = media.audio.flatMap { player.currentItem?.currentMediaSelection.selectedMediaOption(in: $0) }
            let tracks = media.audioOptions.enumerated().map { index, option in
                action(option.displayName, "mediaPlayer.audio.\(index)", on: option == selected) {
                    if let group = media.audio { player.currentItem?.select(option, in: group) }
                }
            }
            return submenu(String(localized: "Audio"), "waveform", tracks)
        case .pictureInPicture:
            return action(String(localized: "Picture in Picture"), "mediaPlayer.pictureInPicture", image: "pip.enter") {
                danmaku.pictureInPicture?.start()
            }
        }
    }

    /// External files first (their choice is remembered per video), then tracks inside the file.
    private func subtitleElements() -> [UIMenuElement] {
        let group = media.legible
        let embedded = group.flatMap { player.currentItem?.currentMediaSelection.selectedMediaOption(in: $0) }
        let select = { (option: AVMediaSelectionOption?) in
            if let group { player.currentItem?.select(option, in: group) }
        }
        var elements = [action(String(localized: "Off"), "subtitle.off",
                               on: subtitles.selection == nil && embedded == nil) {
            subtitles.selection = nil
            select(nil)
        }]
        elements += subtitles.tracks.map { track in
            action(track.label, "subtitle.track.\(track.id)", on: subtitles.selection == track.id) {
                subtitles.selection = track.id
                select(nil)
            }
        }
        elements += media.subtitleOptions.enumerated().map { index, option in
            action(option.displayName, "subtitle.embedded.\(index)",
                   on: subtitles.selection == nil && option == embedded) {
                subtitles.selection = nil
                select(option)
            }
        }
        return elements
    }

    private func submenu(_ title: String, _ image: String, _ children: [UIMenuElement]) -> UIMenu {
        UIMenu(title: title, image: UIImage(systemName: image), children: children)
    }

    private func action(_ title: String, _ id: String, image: String? = nil, on: Bool = false,
                        handler: @escaping () -> Void) -> UIAction {
        let action = UIAction(title: title, image: image.flatMap { UIImage(systemName: $0) },
                              state: on ? .on : .off) { _ in handler() }
        action.accessibilityIdentifier = id
        return action
    }
}

private extension View {
    func sheetHost(isPresented: Binding<Bool>, danmaku: DanmakuControls) -> some View {
        sheet(isPresented: isPresented) {
            DanmakuSettingsForm(controls: danmaku) { isPresented.wrappedValue = false }
        }
    }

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
    let seeker: PlayerSeeker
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
                    let position = seeker.position
                    if position.isFinite { seconds = min(length, max(0, position)) }
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    private func seek() {
        seeker.seek(to: seconds)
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
