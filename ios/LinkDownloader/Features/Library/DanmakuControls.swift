import SwiftUI

struct DanmakuOptions: Codable, Equatable {
    var enabled = true
    var stride = 2
    var opacity = 0.82
    var size = 1.0
    var area = 75
    // Older saved options have no weight field.
    private var minimumWeight: Int?
    var blockLevel: Int {
        get { minimumWeight ?? 0 }
        set { minimumWeight = newValue }
    }
}

@MainActor @Observable
final class DanmakuControls {
    var showingItems = false
    var available = false
    var pip = false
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

@MainActor @Observable
final class SubtitleControls {
    var tracks: [SubtitleTrack] = []
    var selection: String? {
        didSet { UserDefaults.standard.set(selection, forKey: "player.subtitle.\(key)") }
    }
    private var key = "global"
    func configure(_ tracks: [SubtitleTrack], key: String) {
        self.key = key
        self.tracks = tracks
        let saved = UserDefaults.standard.string(forKey: "player.subtitle.\(key)")
        selection = tracks.contains { $0.id == saved } ? saved : nil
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
                    Button("Off") { subtitles.selection = nil }
                        .accessibilityIdentifier("subtitle.off")
                    ForEach(subtitles.tracks) { track in
                        Button(track.label) { subtitles.selection = track.id }
                            .accessibilityIdentifier("subtitle.track.\(track.id)")
                    }
                } label: {
                    Image(systemName: "captions.bubble.fill").frame(width: 44, height: 44)
                        .foregroundStyle(subtitles.selection == nil ? Color.secondary : Color.accentColor)
                }
                .accessibilityLabel("Subtitles")
                .accessibilityIdentifier("subtitle.picker")
            }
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
        .background(.regularMaterial, in: Capsule())
        .padding(.leading, 16).padding(.bottom, 112)
        .sheet(isPresented: $settings) {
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
                    Button("Done") { settings = false }
                        .accessibilityIdentifier("danmaku.done")
                }
            }
            .presentationDetents([.fraction(0.5), .large])
            .presentationCompactAdaptation(.none)
            .presentationDragIndicator(.visible)
        }
    }
}
