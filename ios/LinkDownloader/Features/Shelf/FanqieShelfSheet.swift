import CoreKit
import Nuke
import NukeUI
import SwiftUI

/// The reader's own bookshelf on fanqienovel.com: pick books, then add or download them.
struct FanqieShelfSheet: View {
    @State var viewModel: FanqieShelfViewModel
    @State var loginViewModel: LoginViewModel
    /// "TXT" or "EPUB", as chosen in the settings.
    let fileFormat: String
    /// Book addresses, and whether they also download at once.
    let onSubmit: ([String], Bool) -> Void

    private enum WebPage: Identifiable {
        case login(clearOld: Bool)
        case verification

        var id: String {
            switch self {
            case .login: "login"
            case .verification: "verification"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @State private var webPage: WebPage?
    @State private var tapFeedbackCount = 0

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.background.ignoresSafeArea())
                .navigationTitle("我的番茄书架")
                .navigationBarTitleDisplayMode(.inline)
                .sensoryFeedback(Motion.Feedback.buttonTap, trigger: tapFeedbackCount)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") {
                            viewModel.close() // before the closing animation: nothing may be added after this tap
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("刷新书架", systemImage: "arrow.clockwise", action: reload)
                            .disabled(viewModel.state == .loading)
                    }
                }
        }
        .task {
            if viewModel.state == .loading { await viewModel.load() }
        }
        .onDisappear { viewModel.close() }
        .interactiveDismissDisabled(viewModel.isSubmitting)
        .sheet(item: $webPage) { page in
            webSheet(page)
                .presentationDetents([.large])
                .presentationContentInteraction(.scrolls)
                .presentationCornerRadius(24)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.state {
        case .loading:
            ProgressView("正在读取书架…")
        case .failed(let failure):
            failureView(failure)
        case .ready(let shelf):
            shelfList(shelf)
        }
    }

    private func failureView(_ failure: FanqieShelfFailure) -> some View {
        ContentUnavailableView {
            Label("没有读到书架", systemImage: "books.vertical")
        } description: {
            Text(failure.message)
        } actions: {
            if failure.needsLogin {
                Button("登录番茄小说") {
                    Task {
                        await loginViewModel.reload()
                        let hasOldLogin = loginViewModel.cookieSites.contains { $0.site == LoginViewModel.fanqiePreset.site }
                        webPage = .login(clearOld: hasOldLogin)
                    }
                }
                .buttonStyle(.borderedProminent)
            } else if failure.needsVerification {
                Button("去验证") { webPage = .verification }
                    .buttonStyle(.borderedProminent)
            }
            Button("重试", action: reload)
                .buttonStyle(.bordered)
        }
        .tint(palette.accent)
    }

    @ViewBuilder
    private func webSheet(_ page: WebPage) -> some View {
        switch page {
        case .login(let clearOld):
            WebLoginSheet(
                preset: LoginViewModel.fanqiePreset,
                clearExistingCookies: clearOld,
                viewModel: loginViewModel,
                onFinish: reload
            )
        case .verification:
            WebLoginSheet(
                preset: LoginViewModel.fanqiePreset,
                clearExistingCookies: false,
                viewModel: loginViewModel,
                verificationURL: LoginViewModel.fanqieShelfURL,
                onFinish: reload
            )
        }
    }

    // MARK: - Shelf

    private func shelfList(_ shelf: FanqieShelf) -> some View {
        let books = shelf.books(matching: viewModel.query, in: viewModel.group)
        return List {
            Section {
                ForEach(books) { book in
                    bookRow(book)
                }
            } header: {
                countRow(shown: books.count, shelf: shelf)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .overlay {
            if books.isEmpty {
                ContentUnavailableView(
                    shelf.books.isEmpty ? "书架里暂时没有网页版可读的书" : "没有匹配的书",
                    systemImage: shelf.books.isEmpty ? "books.vertical" : "magnifyingglass"
                )
            }
        }
        .searchable(text: $viewModel.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索书名或分组")
        .safeAreaInset(edge: .bottom, spacing: 0) { actionPanel }
        .toolbar {
            if shelf.groups.contains(where: { !$0.isEmpty }) {
                ToolbarItem(placement: .primaryAction) { groupMenu(shelf.groups) }
            }
        }
    }

    private func groupMenu(_ groups: [String]) -> some View {
        Menu {
            Picker("分组", selection: $viewModel.group) {
                Text("全部").tag(String?.none)
                ForEach(groups, id: \.self) { name in
                    Text(name.isEmpty ? "未分组" : name).tag(String?.some(name))
                }
            }
        } label: {
            Label("分组", systemImage: viewModel.group == nil ? "folder" : "folder.fill")
        }
    }

    private func countRow(shown: Int, shelf: FanqieShelf) -> some View {
        let count = shown == shelf.books.count ? "共 \(shown) 本" : "显示 \(shown) / \(shelf.books.count) 本"
        return HStack {
            Text(shelf.skipped > 0 ? "\(count) · 已跳过 \(shelf.skipped) 条" : count)
                .monospacedDigit()
            Spacer()
            if !viewModel.picked.isEmpty {
                Button("清空已选") { viewModel.clearPicked() }
                    .font(.footnote)
            }
        }
        .textCase(nil)
    }

    private func bookRow(_ book: FanqieBook) -> some View {
        let isPicked = viewModel.picked.contains(book.url)
        return Button {
            viewModel.toggle(book)
            tapFeedbackCount += 1
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isPicked ? palette.accent : palette.textTertiary)
                ShelfCover(url: URL(string: book.cover))
                VStack(alignment: .leading, spacing: 4) {
                    Text(book.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.text)
                        .lineLimit(2)
                    if !book.group.isEmpty {
                        Text(book.group)
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isSubmitting)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
        .listRowBackground(isPicked ? palette.tintAccent : palette.surface)
    }

    private var actionPanel: some View {
        VStack(spacing: 10) {
            Text("已选 \(viewModel.picked.count) 本")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(palette.textSecondary)
            HStack(spacing: 10) {
                Button { submit(download: false) } label: {
                    Text("加入解析").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button { submit(download: true) } label: {
                    Text(viewModel.isSubmitting ? "核对账号…" : "下载 \(fileFormat)").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .font(.subheadline.weight(.semibold))
            .buttonBorderShape(.roundedRectangle(radius: 14))
            .controlSize(.large)
            .tint(palette.accent)
            .disabled(viewModel.picked.isEmpty || viewModel.isSubmitting)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider().overlay(palette.border) }
    }

    private func reload() {
        Task { await viewModel.load(refresh: true) }
    }

    private func submit(download: Bool) {
        Task {
            guard let urls = await viewModel.submit() else { return }
            onSubmit(urls, download)
            dismiss()
        }
    }
}

/// Covers show what somebody reads, so unlike other covers they are never written to disk.
private struct ShelfCover: View {
    let url: URL?

    private static let size = CGSize(width: 45, height: 60)
    private static let pipeline = ImagePipeline {
        $0.dataLoader = DataLoader(configuration: .ephemeral)
        $0.dataCache = nil
    }

    @Environment(\.palette) private var palette

    var body: some View {
        LazyImage(request: url.map { CoverImagePipeline.makeRequest(url: $0, targetSize: Self.size) }) { state in
            if let image = state.image {
                image.resizable().scaledToFill()
            } else {
                Image(systemName: "book.closed").foregroundStyle(palette.textTertiary)
            }
        }
        .pipeline(Self.pipeline)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(palette.subtle)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
    }
}
