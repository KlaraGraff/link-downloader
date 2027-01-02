import CoreKit
import PanKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Home screen: Claude-style greeting empty state + parsed result cards + bottom composer with smart link routing (WO-05).
struct HomeView: View {
    let showsMenuButton: Bool
    @Bindable var viewModel: HomeViewModel

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var greeting: String = Greetings.pick(nickname: "")
    @State private var greetingSlot: String = Greetings.slot()
    @State private var pasteTriggerCount: Int = 0
    @State private var submitTriggerCount: Int = 0
    @State private var selectionTriggerCount: Int = 0
    @State private var warningTriggerCount: Int = 0
    @State private var isDownloadOptionsPresented: Bool = false
    @State private var pendingPostOptionsAction: (() -> Void)?
    @State private var isTorrentImporterPresented: Bool = false
    @State private var isCatalogImporterPresented = false
    @State private var isFanqieShelfPresented: Bool = false
    @State private var deferredAutoSubmitText: String?
    @State private var playerTarget: MediaPlayerTarget?
    @State private var quickLookURL: URL?
    @FocusState private var isInputFocused: Bool

    init(showsMenuButton: Bool, viewModel: HomeViewModel) {
        self.showsMenuButton = showsMenuButton
        self.viewModel = viewModel
    }

    private var showsEmptyState: Bool {
        viewModel.cards.isEmpty || viewModel.showFreshEmptyState
    }

    var body: some View {
        ZStack {
            if showsEmptyState {
                emptyHero
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isInputFocused = false
                    }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
            } else {
                resultCardList
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
            }
        }
            .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: showsEmptyState)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if router.hasQueuedPanLinks || router.hasQueuedTelegramLinks {
                        queuedLinksBanner
                            .padding(.horizontal, 12)
                            .padding(.bottom, 6)
                    }

                    composerBar
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .padding(.bottom, 10)
                }
            }
            .background(palette.background.ignoresSafeArea())
            .sensoryFeedback(Motion.Feedback.selection, trigger: selectionTriggerCount)
            .sensoryFeedback(Motion.Feedback.warning, trigger: warningTriggerCount)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if showsMenuButton {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            isInputFocused = false
                            withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                                router.isSidebarOpen = true
                            }
                        } label: {
                            Image(systemName: "line.3.horizontal")
                                .font(.body.weight(.medium))
                                .foregroundStyle(palette.text)
                        }
                        .accessibilityLabel("打开侧边栏")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isInputFocused = false
                        router.push(.tasks)
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "arrow.down.circle")
                                .font(.body.weight(.medium))
                                .foregroundStyle(palette.text)
                            if env.activeTaskCount > 0 {
                                Text("\(env.activeTaskCount)")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .foregroundStyle(palette.onAccent)
                                    .contentTransition(.numericText())
                                    .animation(
                                        Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                                        value: env.activeTaskCount
                                    )
                                    .padding(.horizontal, 4)
                                    .background(palette.brand, in: Capsule())
                                    .offset(x: 6, y: -5)
                            }
                        }
                    }
                    .accessibilityLabel("下载列表")
                }
            }
            .onAppear {
                viewModel.bindIfNeeded(core: env.core, panEngine: env.panEngine)
                refreshGreetingIfNeeded()
                syncPendingInput()
            }
            .task {
                viewModel.bindIfNeeded(core: env.core, panEngine: env.panEngine)
                await viewModel.loadDefaultPreferences()
            }
            .onChange(of: router.pendingInputText) { _, _ in
                syncPendingInput()
            }
            .onChange(of: router.pendingInputNonce) { _, _ in
                syncPendingInput()
            }
            .onChange(of: router.path) { _, _ in
                syncPendingInput()
            }
            .onChange(of: env.isEngineReady) { _, ready in
                guard ready, let pending = deferredAutoSubmitText else { return }
                deferredAutoSubmitText = nil
                submitText(pending)
            }
            .onChange(of: viewModel.savedNotice) { _, notice in
                // Other pages are on top while the path is not empty; the download list has its own message.
                // An old notice can arrive late, when this page comes back.
                guard let notice, router.path.isEmpty, !router.isSettingsSheetPresented,
                      Date().timeIntervalSince(notice.date) < SavedNotice.lifetime else { return }
                router.showToast(notice.text)
            }
            .onChange(of: env.nickname) { _, newName in
                greeting = Greetings.pick(nickname: newName, avoiding: greeting)
            }
            // MARK: - Sub-Sheets (Native .sheet + .presentationDetents)
            .sheet(isPresented: qualitySheetBinding) {
                if let card = viewModel.activeQualityCard, let media = card.parsedMedia {
                    QualityPickerSheet(
                        media: media,
                        selectedIndex: card.selectedOptionIndex,
                        pickedImages: card.pickedImages,
                        onSelect: { idx in
                            viewModel.selectOption(cardID: card.id, optionIndex: idx)
                        },
                        onOpenLogin: {
                            router.activeSheet = .login
                        }
                    )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(24)
                }
            }
            .sheet(isPresented: episodeSheetBinding) {
                if let list = viewModel.episodeList {
                    EpisodePickerSheet(
                        list: list,
                        existingURLs: Set(viewModel.cards.map(\.sourceURL)),
                        loginViewModel: LoginViewModel(authService: env.core.authService),
                        onSubmit: { episodes, autoDownload, maxRes in
                            Task {
                                let enqueued = await viewModel.submitEpisodes(
                                    episodes,
                                    autoDownload: autoDownload,
                                    targetMaxResolution: maxRes
                                )
                                if autoDownload && enqueued > 0 {
                                    await refreshActiveTaskBadge()
                                    router.showToast("已将 \(enqueued) 个视频加入下载队列")
                                }
                            }
                        }
                    )
                    .id(ObjectIdentifier(list)) // another list starts without the rows picked in this one
                    .presentationCornerRadius(24)
                }
            }
            .onChange(of: viewModel.episodeList?.closedMessage) { _, message in
                guard let message else { return }
                viewModel.closeEpisodeList()
                router.showToast(message)
            }
            .sheet(isPresented: $isFanqieShelfPresented) {
                FanqieShelfSheet(
                    viewModel: FanqieShelfViewModel(service: PythonFanqieShelfService(runtime: env.core.pythonRuntime)),
                    loginViewModel: LoginViewModel(authService: env.core.authService),
                    fileFormat: "TXT",
                    onSubmit: { urls, download in
                        Task {
                            let enqueued = await viewModel.submitLinks(urls, autoDownload: download, targetMaxResolution: 0)
                            if enqueued > 0 {
                                await refreshActiveTaskBadge()
                                router.showToast("已将 \(enqueued) 本小说加入下载队列")
                            }
                        }
                    }
                )
                .presentationCornerRadius(24)
            }
            .sheet(isPresented: gallerySheetBinding) {
                if let card = viewModel.activeGalleryCard, let media = card.parsedMedia {
                    GalleryPickerSheet(
                        media: media,
                        initialPicked: card.pickedImages,
                        initialSelectedOptionIndex: card.selectedOptionIndex,
                        onApplyAndDownload: { picked, optionIndex in
                            viewModel.updatePickedImages(cardID: card.id, picked: picked)
                            viewModel.selectOption(cardID: card.id, optionIndex: optionIndex)
                            Task { await enqueueCardAndNotify(cardID: card.id) }
                        },
                        onSaveSelectionOnly: { picked, optionIndex in
                            viewModel.updatePickedImages(cardID: card.id, picked: picked)
                            viewModel.selectOption(cardID: card.id, optionIndex: optionIndex)
                        }
                    )
                    .presentationCornerRadius(24)
                }
            }
            .sheet(isPresented: clipSheetBinding) {
                if let card = viewModel.activeClipCard, let media = card.parsedMedia {
                    ClipRangeSheet(
                        media: media,
                        selectedOptionTag: card.selectedOption?.tag ?? "",
                        initialRange: card.lastClipRange,
                        onConfirm: { range in
                            Task {
                                await enqueueCardAndNotify(cardID: card.id, clipRange: range)
                            }
                        }
                    )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(24)
                }
            }
            .sheet(isPresented: commentsSheetBinding) {
                if let card = viewModel.activeCommentsCard, let media = card.parsedMedia {
                    CommentsExportSheet(
                        media: media,
                        viewModel: viewModel,
                        cardID: card.id
                    )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(24)
                }
            }
            .sheet(
                isPresented: Binding(
                    get: { horizontalSizeClass != .regular && isDownloadOptionsPresented },
                    set: { if !$0 { isDownloadOptionsPresented = false } }
                ),
                onDismiss: {
                    if let action = pendingPostOptionsAction {
                        pendingPostOptionsAction = nil
                        action()
                    }
                }
            ) {
                DownloadOptionsPopover(
                    flags: $viewModel.downloadDefaults,
                    onOpenSettings: {
                        pendingPostOptionsAction = { router.openSettings() }
                    },
                    onOpenLogin: {
                        pendingPostOptionsAction = { router.activeSheet = .login }
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(24)
            }
            .fileImporter(
                isPresented: $isTorrentImporterPresented,
                allowedContentTypes: TorrentImporter.allowedContentTypes,
                allowsMultipleSelection: false
            ) { result in
                handleTorrentImportResult(result)
            }
            .quickLookPreview($quickLookURL)
            .fullScreenCover(item: $playerTarget) { target in
                MediaPlayerSheet(target: target)
            }
    }

    // MARK: - Empty Hero (M0 Greeting Preserved)

    private var emptyHero: some View {
        VStack(spacing: 16) {
            SparkMark(size: 50, busy: !env.isEngineReady || viewModel.isProcessingInput)

            Text(greeting)
                .font(AppTypography.greeting)
                .foregroundStyle(palette.text)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            Text("粘贴视频、网盘、磁力或 Telegram 链接即可开始")
                .font(AppTypography.sans(size: 14, weight: .regular, relativeTo: .subheadline))
                .foregroundStyle(palette.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)

            if viewModel.showFreshEmptyState && !viewModel.cards.isEmpty {
                Button {
                    withAnimation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)) {
                        viewModel.showFreshEmptyState = false
                    }
                } label: {
                    Label("回到刚才的 \(viewModel.cards.count) 个解析结果", systemImage: "list.bullet")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .padding(.top, 6)
            }
        }
        .padding(.bottom, 36)
    }

    // MARK: - Result Cards List

    private var resultCardList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    resultHeaderBar
                        .id("results-header")

                    ForEach(viewModel.cards) { card in
                        ResultCardView(
                            card: card,
                            downloadDefaults: $viewModel.downloadDefaults,
                            onOpenQualityPicker: {
                                viewModel.activeQualityCardID = card.id
                            },
                            onOpenGalleryPicker: {
                                viewModel.activeGalleryCardID = card.id
                            },
                            onOpenClipSheet: {
                                viewModel.activeClipCardID = card.id
                            },
                            onOpenCommentsSheet: {
                                viewModel.openComments(cardID: card.id)
                            },
                            onOpenCollection: { key in
                                Task {
                                    do {
                                        try await viewModel.openEpisodeSheet(forKey: key)
                                    } catch {
                                        router.showToast("读取合集列表失败：\(error.localizedDescription)")
                                    }
                                }
                            },
                            onOpenPlaylist: { sheet in
                                viewModel.openPlaylistSheet(sheet)
                            },
                            onSaveCover: {
                                Task {
                                    do {
                                        let savedURL = try await viewModel.saveCover(cardID: card.id)
                                        router.showToast("封面已保存：\(savedURL.lastPathComponent)")
                                    } catch {
                                        router.showToast("保存封面失败：\(error.localizedDescription)")
                                    }
                                }
                            },
                            onOpenDownloaded: {
                                Task { await openDownloaded(card) }
                            },
                            onDownload: {
                                Task { await enqueueCardAndNotify(cardID: card.id) }
                            },
                            onRetry: {
                                Task { await viewModel.retryCard(id: card.id) }
                            },
                            onRemove: {
                                Task {
                                    await viewModel.removeCard(
                                        id: card.id,
                                        animation: Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)
                                    )
                                }
                            },
                            onOpenLogin: {
                                router.activeSheet = .login
                            },
                            onOpenSettings: {
                                router.openSettings(route: .runtimeSelfCheck)
                            },
                            onOpenHelp: {
                                router.push(.help)
                            }
                        )
                        .id(card.id)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .move(edge: .top).combined(with: .opacity),
                                    removal: .opacity
                                )
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 16)
                .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: viewModel.cards.map(\.id))
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: viewModel.revealedCardID) { _, newID in
                guard let targetID = newID else { return }
                withAnimation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)) {
                    proxy.scrollTo(targetID, anchor: .top)
                }
                viewModel.revealedCardID = nil
            }
        }
    }

    private var resultHeaderBar: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("解析结果")
                    .font(.headline)
                    .foregroundStyle(palette.text)

                Text(resultSummaryLine)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textTertiary)
                    .contentTransition(.numericText())
                    .animation(
                        Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                        value: resultSummaryLine
                    )
            }

            Spacer()

            if viewModel.failedRetryableCount > 1 {
                Button {
                    selectionTriggerCount += 1
                    Task { await viewModel.retryAllFailed() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 34, height: 34)
                        .background(palette.subtle, in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(ClaudePressButtonStyle())
                .accessibilityLabel("重试全部失败项")
            }

            Button {
                warningTriggerCount += 1
                Task { await viewModel.clearAllCards() }
            } label: {
                Image(systemName: "trash")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 34, height: 34)
                    .background(palette.subtle, in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(ClaudePressButtonStyle())
            .accessibilityLabel("清空结果列表")

            Button {
                Task {
                    guard let result = await viewModel.enqueueAllReady() else { return }
                    if result.enqueued > 0 {
                        await refreshActiveTaskBadge()
                    }
                    if result.failed > 0 {
                        router.showToast("\(result.failed) 个视频加入下载失败，请重试")
                    } else if result.enqueued > 0 {
                        router.showToast("已将 \(result.enqueued) 个视频加入下载队列")
                    } else if result.skipped > 0 {
                        router.showToast("这些视频都已经在下载或下载好了")
                    }
                }
            } label: {
                Label("全部下载", systemImage: "arrow.down.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(viewModel.readyVideoCount > 0 ? palette.onPrimary : palette.textTertiary)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(palette.primary)
            .disabled(viewModel.readyVideoCount == 0)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
    }

    private var resultSummaryLine: String {
        var parts: [String] = []
        let totalVideos = viewModel.cards.count - viewModel.playlistCount
        if totalVideos > 0 {
            parts.append("\(viewModel.readyVideoCount) / \(totalVideos) 个视频")
        }
        if viewModel.playlistCount > 0 {
            parts.append("\(viewModel.playlistCount) 个合集")
        }
        if viewModel.parsingCount > 0 {
            parts.append("正在解析 \(viewModel.parsingCount) 个")
        }
        if viewModel.failedRetryableCount > 0 {
            parts.append("\(viewModel.failedRetryableCount) 个失败")
        }
        return parts.isEmpty ? "共 \(viewModel.cards.count) 项" : parts.joined(separator: " · ")
    }

    // MARK: - Claude-Style Composer Bar

    private var composerBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(
                "粘贴视频、网盘、磁力或 Telegram 链接…",
                text: $viewModel.inputText,
                axis: .vertical
            )
            .font(AppTypography.composerInput)
            .foregroundStyle(palette.text)
            .lineLimit(1...5)
            .focused($isInputFocused)
            .accessibilityIdentifier("home.linkInput")
            .submitLabel(.go)
            .onSubmit {
                submitText(viewModel.inputText)
            }

            HStack(spacing: 8) {
                Menu {
                    Button {
                        router.activeSheet = .qrScanner
                    } label: {
                        Label("扫二维码 / 识别图片", systemImage: "qrcode.viewfinder")
                    }

                    Button {
                        isDownloadOptionsPresented = true
                    } label: {
                        Label("下载附加选项", systemImage: "checklist")
                    }

                    Button {
                        router.activeSheet = .login
                    } label: {
                        Label("网站登录信息", systemImage: "globe")
                    }

                    Button {
                        router.push(.pan)
                    } label: {
                        Label("网盘分享", systemImage: "externaldrive")
                    }

                    Button {
                        isTorrentImporterPresented = true
                    } label: {
                        Label("打开本地种子 (.torrent)", systemImage: "doc.badge.plus")
                    }

                    Button {
                        router.push(.telegram)
                    } label: {
                        Label("我的 Telegram 对话", systemImage: "paperplane")
                    }

                    Button {
                        Task {
                            do {
                                try await viewModel.openBiliFavorites()
                            } catch {
                                router.showToast("读取 B站收藏夹失败：\(error.localizedDescription)")
                            }
                        }
                    } label: {
                        Label("我的 B站 收藏夹", systemImage: "star")
                    }

                    Button {
                        router.showToast("正在读取我的抖音收藏夹…")
                        openList("读取收藏夹失败") { try await viewModel.openDouyinFavorites() }
                    } label: {
                        Label("我的抖音收藏夹", systemImage: "star.square.on.square")
                    }

                    Button {
                        isCatalogImporterPresented = true
                    } label: {
                        Label("导入快手选集清单", systemImage: "list.bullet.rectangle")
                    }

                    Button {
                        isFanqieShelfPresented = true
                    } label: {
                        Label("我的番茄书架", systemImage: "books.vertical")
                    }

                    Divider()

                    Button {
                        router.openSettings()
                    } label: {
                        Label("下载与外观设置", systemImage: "slider.horizontal.3")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.text)
                        .frame(width: 36, height: 36)
                        .background(.thinMaterial, in: Circle())
                        .overlay(Circle().stroke(palette.border, lineWidth: 1))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Circle())
                }
                .accessibilityLabel("更多操作")
                // Not beside the torrent importer: a view keeps only one of them.
                .fileImporter(isPresented: $isCatalogImporterPresented, allowedContentTypes: [.text, .json, .data]) { result in
                    guard case .success(let file) = result else { return }
                    openList("导入失败") { try await viewModel.importKuaishouCatalog(from: file) }
                }

                // Native PasteButton reads clipboard without system permission prompt (PLAN.md §2).
                PasteButton(payloadType: String.self) { items in
                    guard let pasted = items.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !pasted.isEmpty else {
                        router.showToast("剪贴板里没有可用的文字链接")
                        return
                    }
                    pasteTriggerCount += 1
                    withAnimation(Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion)) {
                        viewModel.inputText = pasted
                    }
                    submitText(pasted)
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(palette.accent)
                .sensoryFeedback(Motion.Feedback.pasteSuccess, trigger: pasteTriggerCount)

                // Download flags pill button
                Button {
                    selectionTriggerCount += 1
                    isDownloadOptionsPresented = true
                } label: {
                    HStack(spacing: 4) {
                        Text(HomeFormatting.flagsSummary(viewModel.downloadDefaults))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(palette.textSecondary)
                .accessibilityLabel("下载选项")
                .popover(isPresented: Binding(
                    get: { horizontalSizeClass == .regular && isDownloadOptionsPresented },
                    set: { if !$0 { isDownloadOptionsPresented = false } }
                )) {
                    DownloadOptionsPopover(
                        flags: $viewModel.downloadDefaults,
                        onOpenSettings: { router.openSettings() },
                        onOpenLogin: { router.activeSheet = .login }
                    )
                    .frame(minWidth: 360, idealWidth: 380, minHeight: 460)
                }

                Spacer(minLength: 4)

                if !trimmedInput.isEmpty {
                    Button {
                        withAnimation(Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion)) {
                            viewModel.inputText = ""
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(palette.textQuaternary)
                            .frame(minWidth: 36, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.75).combined(with: .opacity))
                    .accessibilityLabel("清空输入")
                }

                Button {
                    submitText(viewModel.inputText)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .controlSize(.regular)
                .tint(palette.accent)
                .disabled(trimmedInput.isEmpty)
                .sensoryFeedback(Motion.Feedback.submitLink, trigger: submitTriggerCount)
                .accessibilityLabel("解析链接")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
        .shadow(color: .black.opacity(palette.isDark ? 0.25 : 0.06), radius: 10, y: 3)
        .animation(Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion), value: trimmedInput.isEmpty)
    }

    private func openList(_ failure: String, _ open: @escaping () async throws -> Void) {
        Task {
            do {
                try await open()
            } catch {
                router.showToast("\(failure)：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Sheet Bindings

    private var qualitySheetBinding: Binding<Bool> {
        Binding(
            get: { viewModel.activeQualityCardID != nil },
            set: { if !$0 { viewModel.activeQualityCardID = nil } }
        )
    }

    private var episodeSheetBinding: Binding<Bool> {
        Binding(
            get: { viewModel.episodeList != nil },
            set: { if !$0 { viewModel.closeEpisodeList() } }
        )
    }

    private var gallerySheetBinding: Binding<Bool> {
        Binding(
            get: { viewModel.activeGalleryCardID != nil },
            set: { if !$0 { viewModel.activeGalleryCardID = nil } }
        )
    }

    private var clipSheetBinding: Binding<Bool> {
        Binding(
            get: { viewModel.activeClipCardID != nil },
            set: { if !$0 { viewModel.activeClipCardID = nil } }
        )
    }

    private var commentsSheetBinding: Binding<Bool> {
        Binding(
            get: { viewModel.activeCommentsCardID != nil },
            set: { if !$0 { viewModel.activeCommentsCardID = nil } }
        )
    }

    // MARK: - Actions & Smart Intake Routing

    private var trimmedInput: String {
        viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submitText(_ raw: String) {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return }
        isInputFocused = false
        submitTriggerCount += 1

        Task {
            let route = await viewModel.classifyInput(candidate)
            switch route {
            case .videoURLs(let urls):
                withAnimation(Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion)) {
                    viewModel.inputText = ""
                }
                await viewModel.submitVideoURLs(urls)

            case .panLinks(let links):
                viewModel.inputText = ""
                let payload = HomeViewModel.formatPanLinksPayload(links)
                router.stagePanLinks(links, payload: payload.isEmpty ? candidate : payload, navigateNow: true)
                let provider = links.first?.providerName ?? "网盘"
                router.showToast("已识别为\(provider)链接，已转至网盘页")

            case .telegramLinks(let links):
                viewModel.inputText = ""
                let payload = HomeViewModel.formatTelegramLinksPayload(links)
                router.stageTelegramLinks(links, payload: payload.isEmpty ? candidate : payload, navigateNow: true)
                router.showToast("已识别为 Telegram 链接，已转至 Telegram 页")

            case .mixed(let videoURLs, let panLinks, let telegramLinks):
                withAnimation(Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion)) {
                    viewModel.inputText = ""
                }
                if !videoURLs.isEmpty {
                    if !panLinks.isEmpty {
                        let panPayload = HomeViewModel.formatPanLinksPayload(panLinks)
                        router.stagePanLinks(panLinks, payload: panPayload, navigateNow: false)
                    }
                    if !telegramLinks.isEmpty {
                        let tgPayload = HomeViewModel.formatTelegramLinksPayload(telegramLinks)
                        router.stageTelegramLinks(telegramLinks, payload: tgPayload, navigateNow: false)
                    }
                    var extras: [String] = []
                    if !panLinks.isEmpty { extras.append("\(panLinks.count) 个网盘/BT 链接") }
                    if !telegramLinks.isEmpty { extras.append("\(telegramLinks.count) 个 Telegram 链接") }
                    router.showToast("开始解析 \(videoURLs.count) 个视频，另有 \(extras.joined(separator: "、"))已就绪")
                    await viewModel.submitVideoURLs(videoURLs)
                } else {
                    if !telegramLinks.isEmpty {
                        let tgPayload = HomeViewModel.formatTelegramLinksPayload(telegramLinks)
                        router.stageTelegramLinks(telegramLinks, payload: tgPayload, navigateNow: false)
                    }
                    if !panLinks.isEmpty {
                        let panPayload = HomeViewModel.formatPanLinksPayload(panLinks)
                        router.stagePanLinks(panLinks, payload: panPayload, navigateNow: true)
                        router.showToast("已转至网盘页（\(panLinks.count) 个），另有 \(telegramLinks.count) 个 Telegram 链接已就绪")
                    }
                }

            case .none(let reason):
                router.showToast(reason ?? "未识别到可解析的视频、网盘或 Telegram 链接")
            }
        }
    }

    private var queuedLinksBanner: some View {
        HStack(spacing: 8) {
            if router.hasQueuedPanLinks {
                Button {
                    router.push(.pan)
                } label: {
                    Label("打开网盘/BT (\(router.pendingPanLinks.count))", systemImage: "externaldrive")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }
            if router.hasQueuedTelegramLinks {
                Button {
                    router.push(.telegram)
                } label: {
                    Label("打开 Telegram (\(router.pendingTelegramLinks.count))", systemImage: "paperplane")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
    }

    private func enqueueCardAndNotify(cardID: String, clipRange: TimeRangeSeconds? = nil) async {
        do {
            if let record = try await viewModel.enqueueCard(cardID: cardID, clipRange: clipRange) {
                await refreshActiveTaskBadge()
                if clipRange != nil {
                    router.showToast("片段任务已加入下载队列：\(record.title)")
                } else {
                    router.showToast("已加入下载队列：\(record.title)")
                }
            }
        } catch {
            router.showToast("加入下载失败：\(error.localizedDescription)")
        }
    }

    private func openDownloaded(_ card: HomeResultCard) async {
        let result = await viewModel.downloadedMedia(cardID: card.id)
        // A second tap, a page change or a removed card can come first; do not open on top of it.
        guard playerTarget == nil, quickLookURL == nil, router.path.isEmpty,
              viewModel.cards.contains(where: { $0.id == card.id }), let media = card.parsedMedia else { return }
        let verb = media.isGallery ? "查看" : "播放"
        switch result {
        case .found(.localFile(let url)):
            if RootMediaPresenter.playableExtensions.contains(url.pathExtension.lowercased()) {
                playerTarget = MediaPlayerTarget(title: media.title, source: .localFile(url))
            } else {
                quickLookURL = url
            }
        case .found(.photoLibrary(let id)):
            playerTarget = MediaPlayerTarget(title: media.title, source: .photoLibrary(localIdentifier: id))
        case .found(.missing), .missing:
            router.showToast("原文件不存在或已被移动，可以再次下载")
        case .notReady(let started):
            router.showToast(started ? "还没下完，下完后点封面就能\(verb)" : "还没下载，下完后点封面就能\(verb)")
        }
    }

    private func refreshActiveTaskBadge() async {
        let videoTasks = await env.core.downloadQueue.tasks()
        let panTasks = (try? await env.panEngine.listTasks()) ?? []
        env.activeTaskCount = videoTasks.filter(\.status.isActive).count + panTasks.filter(\.isActive).count
    }

    private func refreshGreetingIfNeeded() {
        let currentSlot = Greetings.slot()
        if currentSlot != greetingSlot {
            greetingSlot = currentSlot
            greeting = Greetings.pick(nickname: env.nickname, avoiding: greeting)
        }
    }

    private func handleTorrentImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            router.showToast("选择种子文件失败：\(error.localizedDescription)")
        case .success(let urls):
            guard let pickedURL = urls.first else { return }
            isInputFocused = false
            Task {
                viewModel.bindIfNeeded(core: env.core, panEngine: env.panEngine)
                do {
                    if !env.isEngineReady {
                        let cachedURL = try await TorrentImporter.importTorrent(
                            from: pickedURL,
                            cachesDirectory: env.core.paths.caches
                        )
                        deferredAutoSubmitText = cachedURL.path
                        router.showToast("已导入种子文件，等待引擎就绪后解析")
                        return
                    }
                    let imported = try await viewModel.importTorrent(from: pickedURL)
                    guard !imported.panLinks.isEmpty else {
                        router.showToast("未能识别该种子文件，请确认文件完整后重试")
                        return
                    }
                    let payload = HomeViewModel.formatPanLinksPayload(imported.panLinks)
                    router.stagePanLinks(
                        imported.panLinks,
                        payload: payload.isEmpty ? imported.cachedURL.path : payload,
                        navigateNow: true
                    )
                    router.showToast("已打开本地种子，已转至网盘页")
                } catch {
                    router.showToast("打开种子文件失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func syncPendingInput() {
        guard router.path.isEmpty, !router.pendingInputText.isEmpty else { return }
        let incoming = router.pendingInputText
        let shouldAutoSubmit = router.shouldAutoSubmitPendingInput
        router.pendingInputText = ""
        router.shouldAutoSubmitPendingInput = false
        viewModel.inputText = incoming
        guard shouldAutoSubmit else { return }
        if env.isEngineReady {
            deferredAutoSubmitText = nil
            submitText(incoming)
        } else {
            deferredAutoSubmitText = incoming
        }
    }
}

#Preview {
    NavigationStack {
        HomeView(showsMenuButton: true, viewModel: HomeViewModel())
    }
    .environment(AppRouter())
    .environment(AppEnvironment.preview)
}
