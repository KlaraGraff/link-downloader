import SwiftUI

/// Empty-state screen for Telegram channel scanning & downloads (wired in M10).
struct TelegramPlaceholderView: View {
    let showsMenuButton: Bool

    @Environment(AppRouter.self) private var router
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("Telegram 频道下载", systemImage: "paperplane")
            } description: {
                Text("支持扫码登录、公开频道扫描与媒体批量下载，将在 M10 里程碑接入。")
            } actions: {
                Button("返回首页") {
                    router.navigate(to: .home)
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("Telegram")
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
}
