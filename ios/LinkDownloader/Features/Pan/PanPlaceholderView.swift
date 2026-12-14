import SwiftUI

/// Empty-state screen for Pan shares (Baidu / Quark / 123 / Mega / PikPak, wired in M9).
struct PanPlaceholderView: View {
    let showsMenuButton: Bool

    @Environment(AppRouter.self) private var router
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("网盘分享浏览", systemImage: "externaldrive")
            } description: {
                Text("支持百度网盘、夸克网盘、123云盘、Mega 与 PikPak。Go 引擎（Pan.xcframework）将在 M9 里程碑接入。")
            } actions: {
                Button("返回首页") {
                    router.navigate(to: .home)
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("网盘")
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
