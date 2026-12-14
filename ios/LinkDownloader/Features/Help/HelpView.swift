import SwiftUI

/// Empty-state help screen (PLAN.md §4 / §10; full guide text wired from `app/help_guide.py` in M11).
struct HelpView: View {
    let showsMenuButton: Bool

    @Environment(AppRouter.self) private var router
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            List {
                Section("快速上手") {
                    Label("在首页点击「粘贴」可直接读取剪贴板链接，无需每次弹权限框", systemImage: "doc.on.clipboard")
                    Label("右滑屏幕边缘或点击左上角菜单按钮可打开侧边栏与分区", systemImage: "sidebar.left")
                    Label("下载后的视频默认保存到系统相册或「文件」App 目录", systemImage: "photo.on.rectangle")
                }

                Section("开发进度") {
                    Text("当前为 M0 工程骨架版本：原生界面、动效体系与模块协议已就绪，解析、下载与网盘引擎将按里程碑 M1–M11 逐步接入。")
                        .font(.footnote)
                        .foregroundStyle(palette.textTertiary)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("新手帮助")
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
