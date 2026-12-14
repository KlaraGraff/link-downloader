import SwiftUI

/// History & sections screen with native `.searchable` and empty-state `ContentUnavailableView`.
struct LibraryView: View {
    let initialSectionID: Int64?
    let initiallyFocusSearch: Bool
    let showsMenuButton: Bool

    @Environment(AppRouter.self) private var router
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var mode: LibraryMode = .downloads
    @State private var searchText: String = ""
    @State private var isSearchPresented: Bool = false

    private enum LibraryMode: String, CaseIterable, Identifiable {
        case downloads = "下载记录"
        case parses = "解析记录"

        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("记录类型", selection: $mode) {
                        ForEach(LibraryMode.allCases) { item in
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
            .searchable(
                text: $searchText,
                isPresented: $isSearchPresented,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "搜索标题、平台或链接"
            )
            .overlay {
                if searchText.isEmpty {
                    ContentUnavailableView {
                        Label(mode == .downloads ? "还没有下载记录" : "还没有解析记录", systemImage: "clock.arrow.circlepath")
                    } description: {
                        Text("下载好的视频与解析历史会保存在本地数据库，方便按分区检索、打开和分享。")
                    } actions: {
                        Button("去首页添加链接") {
                            router.navigate(to: .home)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    ContentUnavailableView.search(text: searchText)
                }
            }
            .navigationTitle(initialSectionID == nil ? "历史记录" : "分区记录")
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
            .onAppear {
                if initiallyFocusSearch {
                    isSearchPresented = true
                }
            }
        }
    }
}

#Preview {
    LibraryView(initialSectionID: nil, initiallyFocusSearch: false, showsMenuButton: true)
        .environment(AppRouter())
}
