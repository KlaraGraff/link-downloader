import SwiftUI

/// Unified download queue screen (video + pan + Telegram) using native SwiftUI `List` & `ContentUnavailableView`.
struct TasksView: View {
    let showsMenuButton: Bool

    @Environment(AppRouter.self) private var router
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var filter: TaskFilter = .all

    private enum TaskFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case active = "进行中"
        case finished = "已完成"

        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("筛选", selection: $filter) {
                        ForEach(TaskFilter.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .overlay {
                ContentUnavailableView {
                    Label("暂无下载任务", systemImage: "arrow.down.circle")
                } description: {
                    Text("在首页解析视频、网盘或 Telegram 链接后，下载任务会统一显示在这里。")
                } actions: {
                    Button("返回首页粘贴链接") {
                        router.navigate(to: .home)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .navigationTitle("下载")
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

#Preview {
    TasksView(showsMenuButton: true)
        .environment(AppRouter())
}
