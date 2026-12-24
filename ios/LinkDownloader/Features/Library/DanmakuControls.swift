import MediaKit
import SwiftUI

@MainActor @Observable
final class DanmakuControls {
    var showingItems = false
    var available = false
    var pip = false
    /// Shows a short message; the player clears it after a few seconds.
    var pipFailed = false
    /// Set only for the glass player; the system controls run their own.
    @ObservationIgnored var pictureInPicture: PlayerPictureInPicture?
    private static let key = "player.danmaku"
    var options: DanmakuOptions {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(options), forKey: Self.key)
        }
    }

    init() {
        let data = UserDefaults.standard.data(forKey: Self.key) ?? Data()
        options = (try? JSONDecoder().decode(DanmakuOptions.self, from: data)) ?? DanmakuOptions()
    }
}

struct DanmakuButtons: View {
    @Bindable var controls: DanmakuControls
    var subtitles: SubtitleControls
    @State private var settings = false

    var body: some View {
        HStack(spacing: 0) {
            if !subtitles.tracks.isEmpty {
                Menu {
                    Button { subtitles.selection = nil } label: {
                        if subtitles.selection == nil { Label("Off", systemImage: "checkmark") }
                        else { Text("Off") }
                    }
                    .accessibilityIdentifier("subtitle.off")
                    ForEach(subtitles.tracks) { track in
                        Button { subtitles.selection = track.id } label: {
                            if subtitles.selection == track.id { Label(track.label, systemImage: "checkmark") }
                            else { Text(verbatim: track.label) }
                        }
                        .accessibilityIdentifier("subtitle.track.\(track.id)")
                    }
                } label: {
                    Image(systemName: "captions.bubble.fill").frame(width: 44, height: 44)
                        .foregroundStyle(subtitles.selection == nil ? Color.secondary : Color.accentColor)
                }
                .accessibilityLabel("Subtitles")
                .accessibilityIdentifier("subtitle.picker")
            }
            if controls.available {
                Button {
                    controls.options.enabled.toggle()
                } label: {
                    Text(verbatim: "弹").bold().frame(width: 44, height: 44)
                        .foregroundStyle(controls.options.enabled ? Color.accentColor : .secondary)
                }
                .accessibilityLabel("Show danmaku")
                .accessibilityIdentifier("danmaku.toggle")
                .accessibilityValue(controls.showingItems ? "visible" : "hidden")
                Button {
                    settings = true
                } label: {
                    Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Danmaku settings")
                .accessibilityIdentifier("danmaku.settings")
            }
        }
        .background(.regularMaterial, in: Capsule())
        .padding(.leading, 16).padding(.bottom, 112)
        .sheet(isPresented: $settings) {
            DanmakuSettingsForm(controls: controls) { settings = false }
        }
    }
}

/// Shared by the old capsule and the glass player's menu.
struct DanmakuSettingsForm: View {
    @Bindable var controls: DanmakuControls
    let done: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Toggle("Show danmaku", isOn: $controls.options.enabled)
                Stepper(value: $controls.options.blockLevel, in: 0...10) {
                    LabeledContent("Block level", value: String(controls.options.blockLevel))
                }
                .accessibilityIdentifier("danmaku.blockLevel")
                LabeledContent("Density") {
                    Picker("Density", selection: $controls.options.stride) {
                        Text("Low").tag(4)
                        Text("Medium").tag(2)
                        Text("High").tag(1)
                    }.pickerStyle(.segmented)
                }
                LabeledContent("Opacity") {
                    Slider(value: $controls.options.opacity, in: 0.1...1)
                }
                LabeledContent("Font size") {
                    Slider(value: $controls.options.size, in: 0.7...1.6, step: 0.1)
                }
                LabeledContent("Display area") {
                    Picker("Display area", selection: $controls.options.area) {
                        ForEach([25, 50, 75, 100], id: \.self) { percent in
                            Text(verbatim: "\(percent)%").tag(percent)
                        }
                    }.pickerStyle(.segmented)
                }
            }
            .navigationTitle("Danmaku settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done", action: done)
                    .accessibilityIdentifier("danmaku.done")
            }
        }
        .presentationDetents([.fraction(0.5), .large])
        .presentationCompactAdaptation(.none)
        .presentationDragIndicator(.visible)
    }
}
