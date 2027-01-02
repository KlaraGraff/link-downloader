import CoreKit
import MediaKit
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Native `FileDocument` wrapper for exporting downloaded media via `.fileExporter`.
private struct ExportableMediaDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.item, .data, .movie, .image, .audio] }

    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.featureUnsupported)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: fileURL, options: [])
    }
}

private struct LibraryCommentsTarget: Identifiable {
    let id = UUID().uuidString
    let media: ParsedMedia
    let viewModel: HomeViewModel
    let cardID: String
}

/// History & sections screen with native `List`, `.searchable`, `.quickLookPreview`, `VideoPlayer`, `ShareLink`, and `.fileExporter`.
struct LibraryView: View {
    let initialSectionID: Int64?
    var initiallyFocusSearch: Bool = false
    let showsMenuButton: Bool

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var viewModel: LibraryViewModel?
    @State private var isSearchPresented: Bool = false
    @State private var lastConsumedSearchNonce: UInt64 = 0
    @State private var searchDebounceTask: Task<Void, Never>?

    @State private var quickLookURL: URL?
    @State private var playerTarget: MediaPlayerTarget?
    @State private var openTask: Task<Void, Never>?
    @State private var detailItem: HistoryItem?
    @State private var shareTarget: HistoryItem?
    @State private var sharedCopy: PreparedMediaExport?
    @State private var commentsTarget: LibraryCommentsTarget?
    @State private var isSectionEditorPresented: Bool = false

    @State private var preparedExport: PreparedMediaExport?
    @State private var isFileExporterPresented: Bool = false

    @State private var renameHistoryTarget: HistoryItem?
    @State private var renameParseTarget: ParseRecord?
    @State private var renameDraft: String = ""

    @State private var isClearConfirmPresented: Bool = false
    @State private var removalPlan: HistoryRemovalPlan?
    @State private var confirmedRemoval: (plan: HistoryRemovalPlan, originals: Bool)?
    @State private var isPlanningRemoval = false
    @State private var feedbackTrigger: Int = 0

    var body: some View {
        Group {
            if let vm = viewModel {
                libraryContent(vm)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.background.ignoresSafeArea())
            }
        }
        .navigationTitle(navigationTitleText)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if let vm = viewModel, vm.isSelecting {
                selectionToolbar(vm)
            } else {
                browsingToolbar
            }
        }
        .quickLookPreview($quickLookURL)
        .fullScreenCover(item: $playerTarget) { target in
            MediaPlayerSheet(target: target)
        }
        .sheet(item: $detailItem) { item in
            if let vm = viewModel {
                HistoryDetailSheet(
                    item: item,
                    rows: vm.selectedDetailRows,
                    mediaInfo: vm.selectedDetailMediaInfo,
                    isLoading: vm.isLoadingDetails,
                    errorMessage: vm.detailErrorMessage
                )
            }
        }
        .sheet(item: $shareTarget, onDismiss: {
            sharedCopy?.removeTemporaryCopy()
            sharedCopy = nil
        }) { item in
            if let vm = viewModel {
                MediaShareSheet(title: item.title, export: $sharedCopy) { onProgress in
                    try await vm.prepareExport(for: item, onProgress: onProgress)
                } onFailure: { message in
                    router.showToast("无法分享：\(message)")
                }
            }
        }
        .sheet(item: $commentsTarget) { target in
            CommentsExportSheet(
                media: target.media,
                viewModel: target.viewModel,
                cardID: target.cardID
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isSectionEditorPresented) {
            if let vm = viewModel {
                SectionEditorSheet(viewModel: vm) {
                    syncEnvironment(from: vm)
                }
            }
        }
        .fileExporter(
            isPresented: $isFileExporterPresented,
            document: preparedExport.map { ExportableMediaDocument(fileURL: $0.fileURL) },
            contentType: preparedExport?.contentType ?? .data,
            defaultFilename: preparedExport?.suggestedFilename ?? "media"
        ) { result in
            let current = preparedExport
            preparedExport = nil
            current?.removeTemporaryCopy()
            switch result {
            case .success:
                router.showToast("已导出文件")
            case .failure(let error):
                router.showToast("导出失败：\(error.localizedDescription)")
            }
        }
        .alert(
            "重命名",
            isPresented: Binding(
                get: { renameHistoryTarget != nil || renameParseTarget != nil },
                set: {
                    if !$0 {
                        renameHistoryTarget = nil
                        renameParseTarget = nil
                    }
                }
            )
        ) {
            TextField("输入新标题", text: $renameDraft)
            Button("取消", role: .cancel) {
                renameHistoryTarget = nil
                renameParseTarget = nil
            }
            Button("保存") {
                commitRename()
            }
        } message: {
            Text("仅修改记录显示标题，不影响原始链接。")
        }
        .confirmationDialog(
            (viewModel?.mode ?? .downloads) == .downloads ? "清空全部下载记录？" : "清空全部解析记录？",
            isPresented: $isClearConfirmPresented,
            titleVisibility: .visible
        ) {
            Button("清空", role: .destructive) {
                commitClearCurrentMode()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清除历史列表记录，不会删除已保存到相册或「文件」App 的视频。")
        }
        .sheet(item: $removalPlan, onDismiss: runConfirmedRemoval) { plan in
            HistoryDeleteSheet(plan: plan) { confirmedRemoval = (plan, $0) }
        }
        .sensoryFeedback(Motion.Feedback.buttonTap, trigger: feedbackTrigger)
        .task(id: env.isEngineReady) {
            if viewModel == nil {
                let vm = LibraryViewModel(
                    library: env.core.library,
                    mediaSaver: env.core.mediaSaver,
                    muxer: env.media.muxer,
                    photoDeleter: LinkDownloaderApp.isUITestIsolated ? FakePhotoDeleter() : SystemPhotoDeleter(),
                    paths: env.core.paths,
                    removal: env.historyRemoval,
                    initialSectionID: initialSectionID
                )
                viewModel = vm
                if initiallyFocusSearch || router.shouldFocusLibrarySearch {
                    lastConsumedSearchNonce = router.searchFocusNonce
                    isSearchPresented = true
                }
            }
            guard let vm = viewModel, !vm.hasLoaded else { return }
            await vm.loadIfNeeded(engineReady: env.isEngineReady)
            syncEnvironment(from: vm)
        }
        .onChange(of: initialSectionID) { _, newValue in
            guard let vm = viewModel else { return }
            vm.selectSection(newValue)
            Task { await reloadAndSync() }
        }
        .onChange(of: router.searchFocusNonce) { _, newNonce in
            if router.shouldFocusLibrarySearch && newNonce != lastConsumedSearchNonce {
                lastConsumedSearchNonce = newNonce
                isSearchPresented = true
            }
        }
    }

    @ToolbarContentBuilder
    private var browsingToolbar: some ToolbarContent {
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

        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if let vm = viewModel, vm.mode == .downloads, !vm.historyItems.isEmpty {
                    Button {
                        vm.beginSelecting()
                    } label: {
                        Label("选择", systemImage: "checkmark.circle")
                    }
                    .disabled(vm.isRemoving)
                }

                Button {
                    isSectionEditorPresented = true
                } label: {
                    Label("管理分区", systemImage: "folder.badge.gearshape")
                }

                Button {
                    Task { await reloadAndSync() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }

                Divider()

                Button(role: .destructive) {
                    isClearConfirmPresented = true
                } label: {
                    Label(
                        (viewModel?.mode ?? .downloads) == .downloads ? "清空下载记录" : "清空解析记录",
                        systemImage: "trash"
                    )
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(palette.text)
            }
            .accessibilityLabel("更多操作")
        }
    }

    @ToolbarContentBuilder
    private func selectionToolbar(_ vm: LibraryViewModel) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(vm.isEverythingSelected ? "取消全选" : "全选") { vm.toggleSelectAll() }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("完成") {
                withAnimation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)) { vm.endSelecting() }
            }
            .fontWeight(.semibold)
        }
        ToolbarItemGroup(placement: .bottomBar) {
            Spacer()
            Button(role: .destructive) {
                askToDelete(vm.selectedItems, vm: vm)
            } label: {
                Label("删除", systemImage: "trash").labelStyle(.titleAndIcon)
            }
            .tint(.red)
            .disabled(vm.selectedIDs.isEmpty || vm.isRemoving || isPlanningRemoval)
            .accessibilityIdentifier("history.deleteSelected")
        }
    }

    private var navigationTitleText: String {
        if let vm = viewModel, vm.isSelecting { return "已选 \(vm.selectedIDs.count) 项" }
        if let active = viewModel?.activeSection {
            return active.name
        }
        return initialSectionID == nil ? "历史记录" : "分区记录"
    }

    @ViewBuilder
    private func libraryContent(_ vm: LibraryViewModel) -> some View {
        @Bindable var bindableVM = vm

        List {
            Section {
                if !vm.isPanSectionActive {
                    Picker("记录类型", selection: $bindableVM.mode) {
                        Text(vm.hasLoaded ? "下载记录 (\(vm.counts.downloads))" : "下载记录").tag(LibraryDisplayMode.downloads)
                        Text(vm.hasLoaded ? "解析记录 (\(vm.counts.all))" : "解析记录").tag(LibraryDisplayMode.parses)
                    }
                    .pickerStyle(.segmented)
                    .disabled(vm.isSelecting)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                sectionFilterBar(vm)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 2, trailing: 0))
            }

            if vm.mode == .downloads {
                downloadsSection(vm)
            } else {
                parsesSection(vm)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.background.ignoresSafeArea())
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: vm.mode)
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: vm.historyItems.map(\.id))
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: vm.parseRecords.map(\.id))
        .refreshable {
            await reloadAndSync()
        }
        .searchable(
            text: $bindableVM.searchQuery,
            isPresented: $isSearchPresented,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索标题、平台或链接"
        )
        .onChange(of: vm.searchQuery) { _, _ in
            searchDebounceTask?.cancel()
            searchDebounceTask = Task {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                await vm.reload()
            }
        }
        .overlay {
            switch vm.emptyPage(engineReady: env.isEngineReady) {
            case .loading:
                ProgressView()
            case .failed(let message):
                loadFailedView(message)
                    .transition(.opacity)
            case .noRecords:
                emptyStateView(vm)
                    .transition(.opacity)
            case nil:
                EmptyView()
            }
        }
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: isCurrentModeEmpty(vm))
    }

    private func sectionFilterBar(_ vm: LibraryViewModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                sectionCapsule(
                    title: "全部",
                    icon: "tray.full",
                    isSelected: vm.selectedSectionID == nil
                ) {
                    withAnimation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)) {
                        vm.selectSection(nil)
                    }
                    feedbackTrigger += 1
                    Task { await vm.reload() }
                }

                ForEach(vm.visibleSections) { section in
                    sectionCapsule(
                        title: section.itemCount > 0 ? "\(section.name) · \(section.itemCount)" : section.name,
                        icon: section.iconName.isEmpty ? "folder" : section.iconName,
                        isSelected: vm.selectedSectionID == section.id
                    ) {
                        withAnimation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)) {
                            vm.selectSection((vm.selectedSectionID == section.id) ? nil : section.id)
                        }
                        feedbackTrigger += 1
                        Task { await vm.reload() }
                    }
                }

                Button {
                    isSectionEditorPresented = true
                } label: {
                    Label("管理", systemImage: "slider.horizontal.3")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(palette.surface, in: Capsule())
                        .overlay(Capsule().stroke(palette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 2)
        }
    }

    private func sectionCapsule(title: String, icon: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                SectionIconView(
                    iconKey: icon,
                    size: 12,
                    fallbackColor: isSelected ? palette.onAccent : palette.textSecondary,
                    preferBrandColor: !isSelected
                )
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? palette.onAccent : palette.textSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(isSelected ? palette.accent : palette.surface, in: Capsule())
            .overlay(
                Capsule().stroke(isSelected ? Color.clear : palette.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func downloadsSection(_ vm: LibraryViewModel) -> some View {
        if !vm.historyItems.isEmpty {
            Section {
                ForEach(vm.historyItems) { item in
                    Button {
                        if vm.isSelecting { vm.toggleSelection(item) } else { openHistoryItem(item, vm: vm) }
                    } label: {
                        downloadRow(item, vm: vm)
                    }
                    .accessibilityAddTraits(vm.selectedIDs.contains(item.id) ? .isSelected : [])
                    .listRowBackground(vm.selectedIDs.contains(item.id) ? palette.selected : palette.surface)
                    .contextMenu {
                        if !vm.isSelecting { downloadContextMenu(item, vm: vm) }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if !vm.isSelecting {
                            Button {
                                askToDelete([item], vm: vm)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .tint(.red)
                            .disabled(vm.isRemoving)
                        }
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        if !vm.isSelecting {
                            Button {
                                showDetails(for: item, vm: vm)
                            } label: {
                                Label("详情", systemImage: "info.circle")
                            }
                            .tint(palette.accent)
                        }
                    }
                }
            } header: {
                Text("共 \(vm.historyItems.count) 条")
                    .font(AppTypography.sectionHeader)
            }
        }
    }

    private func downloadRow(_ item: HistoryItem, vm: LibraryViewModel) -> some View {
        HStack(spacing: 12) {
            if vm.isSelecting {
                let isSelected = vm.selectedIDs.contains(item.id)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? palette.accent : palette.textQuaternary)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(item.exists ? palette.tintAccent : palette.subtle)
                    .frame(width: 42, height: 42)
                Image(systemName: iconForHistoryItem(item))
                    .font(.body.weight(.medium))
                    .foregroundStyle(item.exists ? palette.accent : palette.textQuaternary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(item.exists ? palette.text : palette.textTertiary)
                    .strikethrough(!item.exists)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    if !item.platform.isEmpty {
                        Text(item.platform)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.tintAccent, in: Capsule())
                    }
                    if !item.quality.isEmpty {
                        Text(item.quality)
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                    }
                    if item.sizeBytes > 0 {
                        Text(LibraryViewModel.formatBytes(item.sizeBytes))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                    }
                    if let secName = vm.sectionName(for: item.sectionID) {
                        Text("· \(secName)")
                            .font(.caption2)
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 4) {
                Text(item.createdAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(palette.textQuaternary)
                if !item.exists {
                    Text("已丢失")
                        .font(.caption2)
                        .foregroundStyle(palette.error)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func downloadContextMenu(_ item: HistoryItem, vm: LibraryViewModel) -> some View {
        Button {
            openHistoryItem(item, vm: vm)
        } label: {
            Label("打开播放", systemImage: "play.circle")
        }

        Button {
            showDetails(for: item, vm: vm)
        } label: {
            Label("详细信息", systemImage: "info.circle")
        }

        if !item.sourceURL.isEmpty {
            Button {
                reparse(sourceURL: item.sourceURL, kind: item.kind, platform: item.platform)
            } label: {
                Label("重新解析", systemImage: "arrow.uturn.left.circle")
            }
        }

        if LibraryViewModel.canFetchComments(platform: item.platform, sourceURL: item.sourceURL) {
            Button {
                openCommentsExport(title: item.title, platform: item.platform, sourceURL: item.sourceURL)
            } label: {
                Label("抓取评论", systemImage: "text.bubble")
            }
        }

        switch LibraryViewModel.shareSource(for: item) {
        case .file(let url):
            ShareLink(item: url, subject: Text(item.title)) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
        case .photos(let count):
            Button {
                shareTarget = item
            } label: {
                Label(count > 1 ? "分享第一张" : "分享", systemImage: "square.and.arrow.up")
            }
        case nil:
            EmptyView()
        }

        if let link = URL(string: item.sourceURL), !item.sourceURL.isEmpty {
            ShareLink(item: link) {
                Label("分享链接", systemImage: "link")
            }
        }

        Button {
            exportHistoryItem(item, vm: vm)
        } label: {
            Label("导出到位置…", systemImage: "square.and.arrow.up.on.square")
        }

        Divider()

        Button {
            renameDraft = item.title
            renameHistoryTarget = item
        } label: {
            Label("重命名", systemImage: "pencil")
        }

        Menu {
            if item.sectionID != nil {
                Button {
                    moveHistoryItem(item, to: nil, vm: vm)
                } label: {
                    Label("移出当前分区", systemImage: "folder.badge.minus")
                }
                Divider()
            }
            ForEach(vm.sections.filter { !$0.isHidden }) { section in
                Button {
                    moveHistoryItem(item, to: section.id, vm: vm)
                } label: {
                    Label(
                        section.name,
                        systemImage: item.sectionID == section.id ? "checkmark" : SectionIconCatalog.systemImage(for: section.iconName)
                    )
                }
            }
        } label: {
            Label("移入分区", systemImage: "folder")
        }

        Divider()

        Button {
            withAnimation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)) { vm.beginSelecting(item) }
        } label: {
            Label("选择", systemImage: "checkmark.circle")
        }
        .disabled(vm.isRemoving)

        Button(role: .destructive) {
            askToDelete([item], vm: vm)
        } label: {
            Label("删除", systemImage: "trash")
        }
        .disabled(vm.isRemoving)
    }

    @ViewBuilder
    private func parsesSection(_ vm: LibraryViewModel) -> some View {
        if !vm.parseRecords.isEmpty {
            Section {
                ForEach(vm.parseRecords) { record in
                    Button {
                        reparse(sourceURL: record.sourceURL, kind: record.kind, platform: record.platform)
                    } label: {
                        parseRecordRow(record, vm: vm)
                    }
                    .listRowBackground(palette.surface)
                    .contextMenu {
                        parseContextMenu(record, vm: vm)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleteParseRecord(record, vm: vm)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text(vm.isPanSectionActive ? "点击任意记录一键重新解析网盘分享" : "点击任意记录一键重新解析")
                    .font(AppTypography.sectionHeader)
            }
        }
    }

    private func parseRecordRow(_ record: ParseRecord, vm: LibraryViewModel) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(palette.subtle)
                    .frame(width: 40, height: 40)
                Image(systemName: record.kind == .pan ? "externaldrive" : "sparkles")
                    .font(.body)
                    .foregroundStyle(palette.accent)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(record.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.text)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    if !record.platform.isEmpty {
                        Text(record.platform)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.tintAccent, in: Capsule())
                    }
                    if !record.summaryInfo.isEmpty {
                        Text(record.summaryInfo)
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                    } else if !record.uploader.isEmpty {
                        Text(record.uploader)
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                    }
                    if let secName = vm.sectionName(for: record.sectionID) {
                        Text("· \(secName)")
                            .font(.caption2)
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 4)

            Image(systemName: "arrow.uturn.left.circle")
                .font(.body)
                .foregroundStyle(palette.textTertiary)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func parseContextMenu(_ record: ParseRecord, vm: LibraryViewModel) -> some View {
        Button {
            reparse(sourceURL: record.sourceURL, kind: record.kind, platform: record.platform)
        } label: {
            Label("重新解析", systemImage: "arrow.uturn.left.circle")
        }

        if LibraryViewModel.canFetchComments(platform: record.platform, sourceURL: record.sourceURL) {
            Button {
                openCommentsExport(title: record.title, platform: record.platform, sourceURL: record.sourceURL)
            } label: {
                Label("抓取评论", systemImage: "text.bubble")
            }
        }

        if !record.sourceURL.isEmpty {
            Button {
                UIPasteboard.general.string = record.sourceURL
                router.showToast("已复制链接")
            } label: {
                Label("复制链接", systemImage: "doc.on.doc")
            }
        }

        Divider()

        Button {
            renameDraft = record.title
            renameParseTarget = record
        } label: {
            Label("重命名", systemImage: "pencil")
        }

        Menu {
            if record.sectionID != nil {
                Button {
                    moveParseRecord(record, to: nil, vm: vm)
                } label: {
                    Label("移出当前分区", systemImage: "folder.badge.minus")
                }
                Divider()
            }
            ForEach(vm.sections.filter { !$0.isHidden }) { section in
                Button {
                    moveParseRecord(record, to: section.id, vm: vm)
                } label: {
                    Label(
                        section.name,
                        systemImage: record.sectionID == section.id ? "checkmark" : SectionIconCatalog.systemImage(for: section.iconName)
                    )
                }
            }
        } label: {
            Label("移入分区", systemImage: "folder")
        }

        Divider()

        Button(role: .destructive) {
            deleteParseRecord(record, vm: vm)
        } label: {
            Label("删除记录", systemImage: "trash")
        }
    }

    private func loadFailedView(_ message: String) -> some View {
        ContentUnavailableView {
            Label("读取历史记录失败", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("重试") {
                Task { await reloadAndSync() }
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func emptyStateView(_ vm: LibraryViewModel) -> some View {
        if !vm.searchQuery.isEmpty {
            ContentUnavailableView.search(text: vm.searchQuery)
        } else {
            ContentUnavailableView {
                Label(
                    vm.mode == .downloads ? "还没有下载记录" : "还没有解析记录",
                    systemImage: "clock.arrow.circlepath"
                )
            } description: {
                Text(
                    vm.selectedSectionID == nil
                        ? "下载好的视频与解析历史会保存在本地数据库，方便按分区检索、打开和分享。"
                        : "当前分区暂无匹配记录，可切换分区或通过长按菜单移入记录。"
                )
            } actions: {
                if vm.selectedSectionID != nil {
                    Button("查看全部记录") {
                        vm.selectSection(nil)
                        Task { await vm.reload() }
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("去首页添加链接") {
                        router.popToRoot()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    // MARK: - Actions

    private func isCurrentModeEmpty(_ vm: LibraryViewModel) -> Bool {
        vm.mode == .downloads ? vm.historyItems.isEmpty : vm.parseRecords.isEmpty
    }

    private func iconForHistoryItem(_ item: HistoryItem) -> String {
        if item.kind == .pan { return "externaldrive" }
        if item.savedURI.hasPrefix("photos://") { return "play.rectangle.fill" }
        return "doc.fill"
    }

    private func openHistoryItem(_ item: HistoryItem, vm: LibraryViewModel) {
        feedbackTrigger += 1
        openTask?.cancel() // only the last tap opens something
        openTask = Task {
            let asset = await vm.resolveOpenAsset(for: item)
            var inPlayer = true
            if case .localFile(let url) = asset { inPlayer = await LibraryViewModel.opensInPlayer(url) }
            guard !Task.isCancelled, playerTarget == nil, quickLookURL == nil else { return }
            switch asset {
            case .photoLibrary(let localIdentifier):
                playerTarget = MediaPlayerTarget(
                    title: item.title,
                    source: .photoLibrary(localIdentifier: localIdentifier),
                    history: item
                )
            case .localFile(let url):
                if inPlayer {
                    playerTarget = MediaPlayerTarget(title: item.title, source: .localFile(url), history: item)
                } else {
                    quickLookURL = url
                }
            case .missing:
                router.showToast("原文件不存在或已被移动")
            }
        }
    }

    private func showDetails(for item: HistoryItem, vm: LibraryViewModel) {
        detailItem = item
        Task {
            _ = try? await vm.loadDetails(for: item)
        }
    }

    private func exportHistoryItem(_ item: HistoryItem, vm: LibraryViewModel) {
        Task {
            do {
                let prepared = try await vm.prepareExport(for: item)
                preparedExport = prepared
                isFileExporterPresented = true
            } catch {
                router.showToast("无法准备导出文件：\(error.localizedDescription)")
            }
        }
    }

    private func moveHistoryItem(_ item: HistoryItem, to sectionID: Int64?, vm: LibraryViewModel) {
        Task {
            do {
                try await vm.moveHistory(id: item.id, sectionID: sectionID)
                syncEnvironment(from: vm)
                router.showToast(sectionID == nil ? "已移出分区" : "已移入分区")
            } catch {
                router.showToast("移动失败：\(error.localizedDescription)")
            }
        }
    }

    private func askToDelete(_ items: [HistoryItem], vm: LibraryViewModel) {
        guard !items.isEmpty, !isPlanningRemoval else { return }
        isPlanningRemoval = true
        Task {
            defer { isPlanningRemoval = false }
            do {
                removalPlan = try await vm.removalPlan(for: items)
            } catch {
                router.showToast("删除失败：\(error.localizedDescription)")
            }
        }
    }

    /// Runs after the sheet is gone, so the system's question and the result don't meet it on screen.
    private func runConfirmedRemoval() {
        guard let vm = viewModel, let confirmed = confirmedRemoval else { return }
        confirmedRemoval = nil
        Task {
            guard let outcome = await vm.remove(confirmed.plan, originals: confirmed.originals) else { return }
            syncEnvironment(from: vm)
            env.refreshSidebarMetadata()   // also right when a search or section hides the rest
            let result = HistoryDeleteSheet.result(outcome)
            if result.isAlert { env.historyRemoval.report(outcome) } else { router.showToast(result.message) }
        }
    }

    private func reparse(sourceURL: String, kind: SectionKind, platform: String) {
        guard let route = LibraryViewModel.reparseRoute(sourceURL: sourceURL, kind: kind, platform: platform) else {
            router.showToast("记录缺少原始链接")
            return
        }
        feedbackTrigger += 1
        switch route {
        case .home(let url, let autoSubmit):
            router.pendingInputText = url
            router.pendingAutoSubmit = autoSubmit
            router.navigate(to: .home)
            router.showToast("正在重新解析")
        case .pan(let url):
            router.pendingInputText = url
            router.navigate(to: .pan)
            router.showToast("正在重新解析网盘分享")
        case .telegram(let url):
            router.pendingInputText = url
            router.navigate(to: .telegram)
            router.showToast("正在重新打开 Telegram 链接")
        }
    }

    private func openCommentsExport(title: String, platform: String, sourceURL: String) {
        let trimmed = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        feedbackTrigger += 1
        let media = ParsedMedia(
            id: "lib-\(abs(trimmed.hashValue))",
            key: "lib-\(abs(trimmed.hashValue))",
            title: title,
            platform: platform,
            sourceURL: trimmed
        )
        let card = HomeResultCard(
            sourceURL: trimmed,
            batchNumber: 0,
            orderInBatch: 0,
            state: .video(media, selectedOptionIndex: 0, pickedImages: nil)
        )
        let commentsVM = HomeViewModel(
            parseService: env.core.parseService,
            downloadQueue: env.core.downloadQueue,
            panEngine: env.panEngine,
            library: env.core.library,
            preferencesStore: env.core.preferencesStore,
            mediaSaver: env.core.mediaSaver,
            storagePaths: env.core.paths
        )
        commentsVM.cards = [card]
        commentsTarget = LibraryCommentsTarget(media: media, viewModel: commentsVM, cardID: card.id)
    }

    private func moveParseRecord(_ record: ParseRecord, to sectionID: Int64?, vm: LibraryViewModel) {
        Task {
            do {
                try await vm.moveParseRecord(id: record.id, sectionID: sectionID)
                syncEnvironment(from: vm)
                router.showToast(sectionID == nil ? "已移出分区" : "已移入分区")
            } catch {
                router.showToast("移动失败：\(error.localizedDescription)")
            }
        }
    }

    private func deleteParseRecord(_ record: ParseRecord, vm: LibraryViewModel) {
        Task {
            do {
                try await vm.deleteParseRecord(id: record.id)
                syncEnvironment(from: vm)
                router.showToast("已删除解析记录")
            } catch {
                router.showToast("删除失败：\(error.localizedDescription)")
            }
        }
    }

    private func commitRename() {
        guard let vm = viewModel else { return }
        let title = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if let target = renameHistoryTarget {
            renameHistoryTarget = nil
            Task {
                do {
                    try await vm.renameHistory(id: target.id, title: title)
                    syncEnvironment(from: vm)
                    router.showToast("已重命名")
                } catch {
                    router.showToast("重命名失败：\(error.localizedDescription)")
                }
            }
        } else if let target = renameParseTarget {
            renameParseTarget = nil
            Task {
                do {
                    try await vm.renameParseRecord(id: target.id, title: title)
                    syncEnvironment(from: vm)
                    router.showToast("已重命名")
                } catch {
                    router.showToast("重命名失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func commitClearCurrentMode() {
        guard let vm = viewModel else { return }
        Task {
            do {
                if vm.mode == .downloads {
                    try await vm.clearHistory()
                    router.showToast("已清空下载记录")
                } else {
                    try await vm.clearParseRecords()
                    router.showToast("已清空解析记录")
                }
                syncEnvironment(from: vm)
            } catch {
                router.showToast("清空失败：\(error.localizedDescription)")
            }
        }
    }

    private func reloadAndSync() async {
        guard let vm = viewModel else { return }
        await vm.reload()
        syncEnvironment(from: vm)
    }

    private func syncEnvironment(from vm: LibraryViewModel) {
        guard vm.hasLoaded, vm.errorMessage == nil else { return }
        env.sections = vm.sections.filter { !$0.isHidden }
        if vm.selectedSectionID == nil && vm.searchQuery.isEmpty {
            env.recentDownloads = Array(vm.historyItems.prefix(12))
        }
    }
}

#Preview {
    NavigationStack {
        LibraryView(initialSectionID: nil, showsMenuButton: false)
    }
    .environment(AppRouter())
    .environment(AppEnvironment.preview)
}
