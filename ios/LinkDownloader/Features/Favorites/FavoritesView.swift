import CoreKit
import SwiftUI
import UIKit

/// Links kept with the star on a parsed card, in the user's own categories.
struct FavoritesView: View {
    private struct Filter: Equatable {
        var book: FavoriteBook?
        var folder: Int?
        var search: String
        var order: FavoriteOrder
    }

    private struct FolderSheet: Identifiable {
        let id = UUID()
        /// Empty: manage the categories. Otherwise: choose where these links go.
        let links: [String]
    }

    let store: FavoritesStore

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @SceneStorage("favorites.order") private var order: FavoriteOrder = .recent
    @State private var folder: Int?
    @State private var search = ""
    /// Nil until the first list is ready.
    @State private var shown: [FavoriteLink]?
    /// Nil when not selecting.
    @State private var selection: Set<String>?

    @State private var folderSheet: FolderSheet?
    @State private var renaming: FavoriteLink?
    @State private var draft = ""
    @State private var removing: [String] = []
    @State private var isRemovePresented = false
    @State private var isClearPresented = false
    @State private var feedbackTrigger = 0

    private var isSelecting: Bool { selection != nil }
    private var animation: Animation { Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion) }

    var body: some View {
        List {
            if let book = store.book {
                Section {
                    folderBar(book)
                        .disabled(isSelecting)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 2, trailing: 0))
                }
                if let shown, !shown.isEmpty {
                    Section {
                        ForEach(shown) { row($0, book: book) }
                    } header: {
                        Text("共 \(shown.count) 条").font(AppTypography.sectionHeader)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.background.ignoresSafeArea())
        .overlay { placeholder }
        .navigationTitle(selection.map { "已选 \($0.count) 条" } ?? "收藏夹")
        .navigationBarTitleDisplayMode(.large)
        .searchable(
            text: $search,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索标题、作者、平台或链接"
        )
        .toolbar {
            if isSelecting { selectionToolbar } else { browsingToolbar }
        }
        .refreshable { await refresh() }
        .task(id: env.isEngineReady) {
            if env.isEngineReady { await refresh() }
        }
        .task(id: Filter(book: store.book, folder: folder, search: search, order: order)) { await applyFilter() }
        .sheet(item: $folderSheet) { target in
            FavoriteFoldersSheet(store: store, links: target.links) { chosen in
                if target.links.isEmpty { folder = chosen }
                selection = nil
            }
        }
        .alert("重命名收藏", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { item in
            TextField("收藏标题", text: $draft)
            Button("取消", role: .cancel) {}
            Button("保存") {
                run(FavoriteRequest(op: "retitle", url: item.url, title: draft), success: "已修改收藏标题")
            }
            .disabled(!FavoriteBook.isValidTitle(draft))
        } message: { _ in
            Text("只改收藏夹里的标题，最多 200 个字。")
        }
        .confirmationDialog("取消收藏这 \(removing.count) 条链接？", isPresented: $isRemovePresented, titleVisibility: .visible) {
            Button("取消收藏", role: .destructive) {
                run(FavoriteRequest(op: "remove", urls: removing), success: "已取消 \(removing.count) 条收藏")
            }
            Button("保留", role: .cancel) {}
        } message: {
            Text("历史记录和下载文件都会保留。")
        }
        .confirmationDialog("清理收藏夹缓存？", isPresented: $isClearPresented, titleVisibility: .visible) {
            Button("清理缓存", role: .destructive) {
                run(FavoriteRequest(op: "clear"), success: "已清空收藏夹缓存，保留所有收藏")
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("保留全部收藏、分类和下载文件，需要时会重新解析。")
        }
        .sensoryFeedback(Motion.Feedback.buttonTap, trigger: feedbackTrigger)
    }

    // MARK: - Parts

    @ViewBuilder
    private var placeholder: some View {
        if store.book == nil {
            if store.loadFailed {
                ContentUnavailableView {
                    Label("没有读到收藏夹", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("重试") { Task { await store.refresh() } }
                }
            } else {
                ProgressView()
            }
        } else if shown?.isEmpty == true {
            if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView.search(text: search)
            } else if folder != nil {
                ContentUnavailableView(
                    "这个分类还没有收藏",
                    systemImage: "folder",
                    description: Text("在「全部」里长按一条收藏，选择「移动到分类」。")
                )
            } else {
                ContentUnavailableView(
                    "还没有收藏",
                    systemImage: "star",
                    description: Text("点解析结果旁的星星，就能把链接收藏在这里。")
                )
            }
        }
    }

    private func folderBar(_ book: FavoriteBook) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                capsule("全部 · \(book.items.count)", isSelected: folder == nil) { folder = nil }
                ForEach(book.folders) { item in
                    capsule("\(item.name) · \(book.counts[item.id] ?? 0)", isSelected: folder == item.id) { folder = item.id }
                }
                capsule("管理", systemImage: "slider.horizontal.3", isSelected: false) { folderSheet = FolderSheet(links: []) }
            }
            .padding(2)
        }
    }

    private func capsule(
        _ title: String, systemImage: String? = nil, isSelected: Bool, action: @escaping () -> Void
    ) -> some View {
        Button {
            feedbackTrigger += 1
            action()
        } label: {
            HStack(spacing: 5) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title).lineLimit(1)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(isSelected ? palette.onAccent : palette.textSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(isSelected ? palette.accent : palette.surface, in: Capsule())
            .overlay(Capsule().stroke(isSelected ? Color.clear : palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func row(_ item: FavoriteLink, book: FavoriteBook) -> some View {
        let isSelected = selection?.contains(item.url) == true
        return Button {
            if isSelecting { toggleSelection(item) } else { open([item.url]) }
        } label: {
            HStack(spacing: 12) {
                if isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? palette.accent : palette.textQuaternary)
                }
                FavoriteRowLabel(item: item, folder: item.folder == 0 ? nil : book.folderName(item.folder))
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .listRowBackground(isSelected ? palette.selected : palette.surface)
        .contextMenu {
            if !isSelecting { menu(item) }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isSelecting {
                Button { askToRemove([item.url]) } label: { Label("取消收藏", systemImage: "star.slash") }
                    .tint(.red)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if !isSelecting {
                Button { folderSheet = FolderSheet(links: [item.url]) } label: { Label("移动", systemImage: "folder") }
                    .tint(palette.accent)
            }
        }
    }

    @ViewBuilder
    private func menu(_ item: FavoriteLink) -> some View {
        Button { open([item.url], renew: true) } label: { Label("重新解析", systemImage: "arrow.clockwise") }
        Button {
            UIPasteboard.general.string = item.url
            router.showToast("已复制链接")
        } label: {
            Label("复制链接", systemImage: "doc.on.doc")
        }
        Button { folderSheet = FolderSheet(links: [item.url]) } label: { Label("移动到分类", systemImage: "folder") }
        Button {
            draft = item.title
            renaming = item
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button {
            withAnimation(animation) { selection = [item.url] }
        } label: {
            Label("选择", systemImage: "checkmark.circle")
        }
        Divider()
        Button(role: .destructive) { askToRemove([item.url]) } label: { Label("取消收藏", systemImage: "star.slash") }
    }

    @ToolbarContentBuilder
    private var browsingToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    withAnimation(animation) { selection = [] }
                } label: {
                    Label("选择", systemImage: "checkmark.circle")
                }
                .disabled(shown?.isEmpty != false)
                Picker(selection: $order) {
                    ForEach(FavoriteOrder.allCases) { Text($0.rawValue).tag($0) }
                } label: {
                    Label("排序", systemImage: "arrow.up.arrow.down")
                }
                .pickerStyle(.menu)
                Button { folderSheet = FolderSheet(links: []) } label: {
                    Label("管理分类", systemImage: "folder.badge.gearshape")
                }
                Divider()
                let bytes = store.book?.bytes ?? 0
                Button(role: .destructive) { isClearPresented = true } label: {
                    Label(
                        bytes > 0 ? "清理缓存 · \(LibraryViewModel.formatBytes(bytes))" : "清理缓存",
                        systemImage: "trash"
                    )
                }
                .disabled(bytes == 0)
            } label: {
                Image(systemName: "ellipsis.circle").foregroundStyle(palette.text)
            }
            .disabled(store.book == nil)
            .accessibilityLabel("更多操作")
        }
    }

    @ToolbarContentBuilder
    private var selectionToolbar: some ToolbarContent {
        let links = selectedLinks
        ToolbarItem(placement: .topBarLeading) {
            Button(links.count == shown?.count ? "取消全选" : "全选") {
                selection = links.count == shown?.count ? [] : Set((shown ?? []).map(\.url))
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("完成") { withAnimation(animation) { selection = nil } }.fontWeight(.semibold)
        }
        ToolbarItemGroup(placement: .bottomBar) {
            Button("解析") { open(links) }.disabled(links.isEmpty)
            Spacer()
            Button("移动") { folderSheet = FolderSheet(links: links) }.disabled(links.isEmpty)
            Spacer()
            Button("取消收藏", role: .destructive) { askToRemove(links) }.tint(.red).disabled(links.isEmpty || store.isWriting)
        }
    }

    // MARK: - Actions

    /// In the order of the list. Only what is on screen can be acted on.
    private var selectedLinks: [String] {
        (shown ?? []).map(\.url).filter { selection?.contains($0) == true }
    }

    private func toggleSelection(_ item: FavoriteLink) {
        feedbackTrigger += 1
        if selection?.remove(item.url) == nil { selection?.insert(item.url) }
    }

    /// Without a list, the page itself shows the error.
    private func refresh() async {
        if let error = await store.refresh(), store.book != nil { router.showToast(error) }
    }

    private func applyFilter() async {
        guard let book = store.book else { return }
        if let folder, !book.folders.contains(where: { $0.id == folder }) {
            self.folder = FavoriteFolder.none.id  // where its links went
            return
        }
        let (folder, search, order) = (folder, search, order)
        let rows = await Task.detached(priority: .userInitiated) {
            book.filtered(folder: folder, search: search, order: order)
        }.value
        guard !Task.isCancelled else { return }
        withAnimation(shown == nil ? nil : animation) { shown = rows }
        selection?.formIntersection(rows.map(\.url))
    }

    private func open(_ links: [String], renew: Bool = false) {
        guard !links.isEmpty else { return }
        feedbackTrigger += 1
        router.openFavorites(links, renew: renew)
    }

    private func askToRemove(_ links: [String]) {
        removing = links
        isRemovePresented = true
    }

    private func run(_ request: FavoriteRequest, success: String) {
        Task {
            let error = await store.edit(request)
            if error == nil { selection = nil }
            router.showToast(error ?? success)
        }
    }
}

extension AppRouter {
    /// Parses the links again from the home page, which also sends cloud-drive and Telegram links to their own pages.
    /// `renew` asks for a new result even if one was kept. Nothing reads kept results on iPhone yet, so it changes nothing.
    func openFavorites(_ links: [String], renew: Bool) {
        deliverPendingInput(links.joined(separator: "\n"), autoSubmit: true)
    }
}

private struct FavoriteRowLabel: View {
    let item: FavoriteLink
    let folder: String?

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.text)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if !item.platform.isEmpty { badge(item.platform, palette.accent, palette.tintAccent) }
                    if item.cached { badge("有缓存", palette.ok, palette.ok.opacity(0.14)) }
                    Text([item.uploader, folder ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Text(Date(timeIntervalSince1970: item.at), style: .relative)
                .font(.caption2)
                .foregroundStyle(palette.textQuaternary)
        }
        .padding(.vertical, 4)
    }

    private func badge(_ text: String, _ color: Color, _ background: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(background, in: Capsule())
    }
}
