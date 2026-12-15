import CoreKit
import SwiftUI

/// Native download flags sheet / popover opened from the Home composer bar (WO-05).
struct DownloadOptionsPopover: View {
    @Binding var flags: DownloadFlags
    let onOpenSettings: () -> Void
    let onOpenLogin: () -> Void
    var preferencesStore: (any PreferencesStore)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppEnvironment.self) private var env: AppEnvironment?

    @State private var persistTask: Task<Void, Never>?

    static let areaOptions: [(Int, String)] = [
        (10, "最上面一小条（10%）"),
        (25, "1/4 屏"),
        (50, "半屏"),
        (75, "3/4 屏"),
        (100, "满屏")
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("附加内容") {
                    Toggle(isOn: $flags.subtitles) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("同时下载字幕")
                                Text("有中文或原语言字幕时一起保存到「字幕」目录")
                                    .font(.caption)
                                    .foregroundStyle(palette.textTertiary)
                            }
                        } icon: {
                            Image(systemName: "captions.bubble")
                        }
                    }

                    Toggle(isOn: $flags.cover) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("同时保存封面")
                                Text("将视频封面原图存入「封面」目录")
                                    .font(.caption)
                                    .foregroundStyle(palette.textTertiary)
                            }
                        } icon: {
                            Image(systemName: "photo")
                        }
                    }
                }

                Section("B站弹幕版") {
                    Toggle(isOn: $flags.danmaku) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("生成弹幕版视频")
                                Text("把弹幕渲染进视频画面，任意播放器可见")
                                    .font(.caption)
                                    .foregroundStyle(palette.textTertiary)
                            }
                        } icon: {
                            Image(systemName: "text.bubble")
                        }
                    }

                    if flags.danmaku {
                        Picker("弹幕显示范围", selection: $flags.danmakuAreaPercent) {
                            ForEach(Self.areaOptions, id: \.0) { value, label in
                                Text(label).tag(value)
                            }
                        }

                        Picker("弹幕流畅度", selection: $flags.danmakuFPS) {
                            Text("60 帧").tag(60)
                            Text("120 帧").tag(120)
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section("快捷入口") {
                    Button {
                        dismiss()
                        onOpenLogin()
                    } label: {
                        Label("网站登录与 Cookie", systemImage: "globe")
                    }
                    .foregroundStyle(palette.text)

                    Button {
                        dismiss()
                        onOpenSettings()
                    } label: {
                        Label("编码偏好、连接数与流量保护", systemImage: "slider.horizontal.3")
                    }
                    .foregroundStyle(palette.text)
                }
            }
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .animation(Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion), value: flags.danmaku)
            .navigationTitle("下载选项")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .onChange(of: flags) { _, newFlags in
                schedulePersist(newFlags)
            }
            .onAppear {
                if flags.uploadToCloud {
                    flags.uploadToCloud = false
                }
            }
        }
    }

    private func schedulePersist(_ newFlags: DownloadFlags) {
        guard let store = preferencesStore ?? env?.core.preferencesStore else { return }
        persistTask?.cancel()
        persistTask = Task {
            await Self.persistDownloadFlags(newFlags, to: store)
        }
    }

    static func persistDownloadFlags(
        _ flags: DownloadFlags,
        to store: any PreferencesStore
    ) async {
        var sanitized = flags
        sanitized.uploadToCloud = false
        var prefs = await store.load()
        guard prefs.defaultDownloadFlags != sanitized else { return }
        prefs.defaultDownloadFlags = sanitized
        await store.save(prefs)
    }
}
