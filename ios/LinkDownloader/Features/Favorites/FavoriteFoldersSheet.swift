import SwiftUI

/// Manages the categories, or chooses the one that `links` move to.
struct FavoriteFoldersSheet: View {
    private enum Naming: Equatable {
        case new
        case rename(FavoriteFolder)
    }

    let store: FavoritesStore
    let links: [String]
    /// A category was tapped, or the links were moved to it.
    let onDone: (_ folder: Int?) -> Void

    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette

    @State private var naming: Naming?
    @State private var draft = ""
    @State private var deleting: FavoriteFolder?
    @State private var errorMessage: String?

    private var isMoving: Bool { !links.isEmpty }

    /// The category that holds all the links, if there is one.
    private var current: Int? {
        let moving = Set(links)
        let ids = Set((store.book?.items ?? []).filter { moving.contains($0.url) }.map(\.folder))
        return isMoving && ids.count == 1 ? ids.first : nil
    }

    var body: some View {
        let current = current
        NavigationStack {
            List {
                Section {
                    Button {
                        draft = ""
                        naming = .new
                    } label: {
                        Label(isMoving ? "新建分类并移入" : "新建分类", systemImage: "folder.badge.plus")
                            .foregroundStyle(palette.accent)
                    }
                } footer: {
                    if let errorMessage { Text(errorMessage).foregroundStyle(palette.error) }
                }
                Section {
                    ForEach(store.book?.folders ?? []) { row($0, isCurrent: $0.id == current) }
                }
            }
            .disabled(store.isWriting)
            .navigationTitle(isMoving ? "移动到分类" : "管理分类")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .alert(
                naming == .new ? "新建分类" : "重命名分类",
                isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }),
                presenting: naming
            ) { target in
                TextField("分类名", text: $draft)
                Button("取消", role: .cancel) {}
                Button("保存") { save(target) }
                    .disabled(store.book?.isValidFolderName(draft, renaming: renamedID(target)) != true)
            } message: { _ in
                Text("最多 40 个字，不能和已有的分类同名。")
            }
            .confirmationDialog(
                "删除分类？",
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible,
                presenting: deleting
            ) { folder in
                Button("删除分类", role: .destructive) {
                    run(FavoriteRequest(op: "delete", folder: folder.id)) {}
                }
                Button("取消", role: .cancel) {}
            } message: { folder in
                Text("「\(folder.name)」里的收藏会移到「未分类」，链接和下载文件都会保留。")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func row(_ folder: FavoriteFolder, isCurrent: Bool) -> some View {
        Button {
            if isMoving {
                run(FavoriteRequest(op: "move", urls: links, folder: folder.id)) { finish(folder.id, "已移动 \(links.count) 条收藏") }
            } else {
                finish(folder.id, nil)
            }
        } label: {
            HStack {
                Label(folder.name, systemImage: folder.id == 0 ? "tray" : "folder").foregroundStyle(palette.text)
                Spacer()
                Text("\(store.book?.counts[folder.id] ?? 0)").monospacedDigit().foregroundStyle(palette.textTertiary)
                if isCurrent { Image(systemName: "checkmark").foregroundStyle(palette.accent) }
            }
        }
        .disabled(isCurrent)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isMoving, folder.id != 0 { manageButtons(folder) }
        }
        .contextMenu {
            if !isMoving, folder.id != 0 { manageButtons(folder) }
        }
    }

    @ViewBuilder
    private func manageButtons(_ folder: FavoriteFolder) -> some View {
        Button { deleting = folder } label: { Label("删除", systemImage: "trash") }.tint(.red)
        Button {
            draft = folder.name
            naming = .rename(folder)
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        .tint(palette.accent)
    }

    private func renamedID(_ target: Naming) -> Int? {
        if case .rename(let folder) = target { return folder.id }
        return nil
    }

    private func save(_ target: Naming) {
        if let id = renamedID(target) {
            run(FavoriteRequest(op: "rename", folder: id, name: draft)) {}
        } else {
            run(FavoriteRequest(op: "create", urls: links, name: draft)) {
                if isMoving { finish(nil, "已新建分类并移入 \(links.count) 条收藏") }
            }
        }
    }

    /// An error stays in the sheet: a toast would be behind it.
    private func run(_ request: FavoriteRequest, then done: @escaping () -> Void) {
        errorMessage = nil
        Task {
            errorMessage = await store.edit(request)
            if errorMessage == nil { done() }
        }
    }

    private func finish(_ folder: Int?, _ message: String?) {
        onDone(folder)
        if let message { router.showToast(message) }
        dismiss()
    }
}
