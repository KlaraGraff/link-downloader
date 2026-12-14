import CoreKit
import SwiftUI

/// Native SwiftUI `Form` settings screen mirroring Android's settings sections (PLAN.md §2 / §4 / §10).
struct SettingsView: View {
    let showsMenuButton: Bool

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var meteredPolicy: MeteredNetworkPolicy = .ask

    var body: some View {
        @Bindable var bindableEnv = env

        NavigationStack {
            Form {
                Section("个人与外观") {
                    TextField("首页称呼（留空不显示）", text: $bindableEnv.nickname)

                    Picker("外观主题", selection: $bindableEnv.themeMode) {
                        ForEach(AppThemeMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }

                    Toggle("深色模式使用纯黑（OLED）", isOn: $bindableEnv.oledDark)
                }

                Section("后台与网络") {
                    Picker("使用移动数据时", selection: $meteredPolicy) {
                        Text("暂停并询问").tag(MeteredNetworkPolicy.ask)
                        Text("照常下载").tag(MeteredNetworkPolicy.allow)
                        Text("仅 Wi-Fi 下载").tag(MeteredNetworkPolicy.wifiOnly)
                    }
                    .onChange(of: meteredPolicy) { _, newValue in
                        let guardService = env.core.netGuard
                        Task { await guardService.setPolicy(newValue) }
                    }
                }

                Section("账号与内核") {
                    Button {
                        router.activeSheet = .login
                    } label: {
                        LabeledContent("网站登录与 Cookie", value: "M8 接入")
                    }
                    .foregroundStyle(palette.text)

                    LabeledContent("Python 内核") {
                        Text(env.runtimeDiagnostics?.pythonVersion ?? "3.13 (M0 占位)")
                            .foregroundStyle(palette.textTertiary)
                    }

                    LabeledContent("解析引擎") {
                        Text(env.runtimeDiagnostics?.ytdlpVersion ?? "M1 接入")
                            .foregroundStyle(palette.textTertiary)
                    }
                }

                Section("关于与许可") {
                    LabeledContent("版本", value: appVersionString)
                    LabeledContent("协议", value: "GPL-3.0")
                    Text("非官方 iOS 移植分支（KlaraGraff/link-downloader），原作者不提供 iOS 支持。")
                        .font(.footnote)
                        .foregroundStyle(palette.textTertiary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if showsMenuButton {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                                router.isSidebarOpen = true
                            }
                        } label: {
                            Image(systemName: "line.3.horizontal")
                                .foregroundStyle(palette.text)
                        }
                        .accessibilityLabel("打开侧边栏")
                    }
                }
            }
        }
    }

    private var appVersionString: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }
}

#Preview {
    SettingsView(showsMenuButton: true)
        .environment(AppRouter())
        .environment(AppEnvironment.preview)
}
