import CoreKit
import QuickLook
import SwiftUI

/// Unified download queue screen (video + pan + Telegram) with per-row `@Observable` rendering and 4 Hz ticker (WO-05).
struct TasksView: View {
    let showsMenuButton: Bool

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var viewModel = TasksViewModel()
    @State private var quickLookURL: URL?
    @State private var playerTarget: MediaPlayerTarget?
    @State private var uncertainPhotoCommitRow: TaskRowModel?

    private static let playableExtensions: Set<String> = ["mp4", "mov", "m4v", "m4a", "mp3", "aac", "wav"]

    var body: some View {
        List {
                Section {
                    Picker("筛选", selection: $viewModel.filter) {
                        ForEach(TasksFilter.allCases) { item in
                            Text(filterTitle(for: item)).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                if viewModel.activeCount > 0 {
                    Section {
                        SpeedSummaryBannerView(viewModel: viewModel) {
                            Task { await viewModel.pauseAll() }
                        }
                    }
                }

                if viewModel.heldByNetworkCount > 0 {
                    Section {
                        meteredHoldBanner
                    }
                }

                if !viewModel.filteredRows.isEmpty {
                    Section {
                        ForEach(viewModel.filteredRows) { row in
                            TaskRowView(
                                row: row,
                                onPause: {
                                    Task { await viewModel.pause(row: row) }
                                },
                                onResume: {
                                    Task { await viewModel.resume(row: row) }
                                },
                                onCancel: {
                                    Task { await viewModel.cancel(row: row) }
                                },
                                onRetry: {
                                    if row.needsPhotoConfirmation {
                                        uncertainPhotoCommitRow = row
                                    } else {
                                        Task { await viewModel.retry(row: row) }
                                    }
                                },
                                onRemove: {
                                    Task { await viewModel.remove(row: row) }
                                },
                                onOpen: {
                                    Task { await openCompletedRow(row) }
                                }
                            )
                            .listRowBackground(palette.surface)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .animation(
                Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion),
                value: viewModel.filteredRows.map(\.id)
            )
            .animation(
                Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion),
                value: viewModel.activeCount > 0
            )
            .animation(
                Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion),
                value: viewModel.heldByNetworkCount > 0
            )
            .overlay {
                if viewModel.filteredRows.isEmpty {
                    if !env.isEngineReady || !viewModel.hasLoaded {
                        ProgressView()
                    } else if let message = viewModel.panListError {
                        ContentUnavailableView {
                            Label("读取网盘任务失败", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(message)
                        } actions: {
                            Button("重试") {
                                Task { await viewModel.reload() }
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        emptyStateView
                            .transition(.opacity)
                    }
                }
            }
            .animation(
                Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion),
                value: viewModel.filteredRows.isEmpty
            )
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

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            Task { await viewModel.pauseAll() }
                        } label: {
                            Label("全部暂停", systemImage: "pause.circle")
                        }
                        .disabled(!viewModel.canPauseAll)

                        Button {
                            Task { await viewModel.resumeAll() }
                        } label: {
                            Label("全部继续", systemImage: "play.circle")
                        }
                        .disabled(!viewModel.canResumeAll)

                        Divider()

                        Button(role: .destructive) {
                            Task {
                                await viewModel.clearFinished()
                                router.showToast("已清理结束的任务")
                            }
                        } label: {
                            Label("清理已完成", systemImage: "trash")
                        }
                        .disabled(!viewModel.hasFinishedRows)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(palette.text)
                    }
                    .accessibilityLabel("任务列表操作")
                }
            }
            .quickLookPreview($quickLookURL)
            .fullScreenCover(item: $playerTarget) { target in
                MediaPlayerSheet(target: target)
            }
            .alert("Was this saved to Photos?", isPresented: Binding(
                get: { uncertainPhotoCommitRow != nil },
                set: { if !$0 { uncertainPhotoCommitRow = nil } }
            ), presenting: uncertainPhotoCommitRow) { row in
                Button("Already in Photos") {
                    Task { await viewModel.resolvePhotosSave(row: row, choice: .alreadySaved) }
                }
                Button("Save Again") {
                    Task { await viewModel.resolvePhotosSave(row: row, choice: .saveAgain) }
                }
            } message: { row in
                Text("Check Photos for “\(row.title)” before saving again to avoid duplicates.")
            }
            // Again when the cloud drive engine runs: its tasks can't be listed before.
            .task(id: env.isEngineReady) {
                viewModel.bindIfNeeded(core: env.core, panEngine: env.panEngine)
                await viewModel.reload(engineReady: env.isEngineReady)
                uncertainPhotoCommitRow = viewModel.uncertainPhotoCommitRow
                env.activeTaskCount = viewModel.activeCount
                viewModel.startObserving()
                viewModel.startProgressTicker()
            }
            .onDisappear {
                viewModel.stopProgressTicker()
                viewModel.stopObserving()
            }
            .onChange(of: viewModel.activeCount) { _, newCount in
                env.activeTaskCount = newCount
            }
            .onChange(of: viewModel.uncertainPhotoCommitRowID) { _, _ in
                if uncertainPhotoCommitRow == nil {
                    uncertainPhotoCommitRow = viewModel.uncertainPhotoCommitRow
                }
            }
            .onChange(of: viewModel.lastToastMessage) { _, newMessage in
                guard let newMessage, !newMessage.isEmpty else { return }
                router.showToast(newMessage)
                viewModel.lastToastMessage = nil
            }
            .onChange(of: viewModel.isMeteredPromptPresented) { _, presented in
                guard presented else { return }
                let forced = viewModel.isMeteredPromptForced
                viewModel.isMeteredPromptPresented = false
                viewModel.isMeteredPromptForced = false
                Task {
                    await env.presentMeteredPrompt(
                        pausedCount: viewModel.meteredPausedCount,
                        remainingBytes: viewModel.remainingBytesForHeldTasks,
                        force: forced
                    )
                }
            }
            .refreshable {
                await viewModel.reload()
            }
    }

    // MARK: - Subviews

    private var meteredHoldBanner: some View {
        Button {
            Task {
                await env.presentMeteredPrompt(
                    pausedCount: viewModel.heldByNetworkCount,
                    remainingBytes: viewModel.remainingBytesForHeldTasks,
                    force: true
                )
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(palette.warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text("流量保护已暂停 \(viewModel.heldByNetworkCount) 个任务")
                        .font(.subheadline.weight(.medium).monospacedDigit())
                        .foregroundStyle(palette.text)
                        .contentTransition(.numericText())
                        .animation(
                            Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                            value: viewModel.heldByNetworkCount
                        )
                    Text("轻点可选择继续用移动数据下载，或等待 Wi-Fi")
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(palette.textQuaternary)
            }
        }
        .listRowBackground(palette.surface)
    }

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label(emptyTitle, systemImage: emptyIcon)
        } description: {
            Text(emptyDescription)
        } actions: {
            if viewModel.filter == .all {
                Button("返回首页粘贴链接") {
                    router.popToRoot()
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("查看全部任务") {
                    viewModel.filter = .all
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var emptyTitle: String {
        switch viewModel.filter {
        case .all: return "暂无下载任务"
        case .active: return "没有进行中的任务"
        case .finished: return "还没有已完成的任务"
        }
    }

    private var emptyIcon: String {
        switch viewModel.filter {
        case .all: return "arrow.down.circle"
        case .active: return "checkmark.circle"
        case .finished: return "tray"
        }
    }

    private var emptyDescription: String {
        switch viewModel.filter {
        case .all:
            return "在首页解析视频、网盘或 Telegram 链接后，下载任务会统一显示在这里。"
        case .active:
            return "所有任务都已结束或尚未开始。"
        case .finished:
            return "完成后的视频、图片与网盘文件会显示在这里，也可前往「历史记录」查看。"
        }
    }

    private func filterTitle(for item: TasksFilter) -> String {
        switch item {
        case .all:
            return viewModel.rows.isEmpty ? item.rawValue : "\(item.rawValue) (\(viewModel.rows.count))"
        case .active:
            let count = viewModel.rows.filter { $0.isActive || $0.isPaused || $0.isFailed }.count
            return count == 0 ? item.rawValue : "\(item.rawValue) (\(count))"
        case .finished:
            let count = viewModel.rows.filter(\.isCompleted).count
            return count == 0 ? item.rawValue : "\(item.rawValue) (\(count))"
        }
    }

    private func openCompletedRow(_ row: TaskRowModel) async {
        let resolved = await viewModel.resolveOpenAsset(for: row)
        switch resolved {
        case .localFile(let url):
            if FileManager.default.fileExists(atPath: url.path) {
                if Self.playableExtensions.contains(url.pathExtension.lowercased()) {
                    playerTarget = MediaPlayerTarget(
                        title: row.title,
                        source: .localFile(url)
                    )
                } else {
                    quickLookURL = url
                }
            } else {
                router.showToast("本地文件不存在，可能已被移动或删除")
            }
        case .photoLibrary(let localIdentifier):
            playerTarget = MediaPlayerTarget(
                title: row.title,
                source: .photoLibrary(localIdentifier: localIdentifier)
            )
        case .missing:
            router.showToast("未找到可打开的文件")
        }
    }
}

/// Isolated subview observing `totalSpeedBytesPerSecond` at 4 Hz so `TasksView.body` and the `List` do not re-evaluate every 250 ms.
private struct SpeedSummaryBannerView: View {
    let viewModel: TasksViewModel
    let onPauseAll: () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(palette.brand)

            VStack(alignment: .leading, spacing: 2) {
                Text("进行中 \(viewModel.activeCount) 个任务")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.text)
                    .contentTransition(.numericText())
                    .animation(
                        Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                        value: viewModel.activeCount
                    )

                if viewModel.totalSpeedBytesPerSecond > 0 {
                    Text("当前总速度 \(HomeFormatting.speed(viewModel.totalSpeedBytesPerSecond))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.textTertiary)
                        .contentTransition(.numericText())
                        .animation(
                            Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                            value: viewModel.totalSpeedBytesPerSecond
                        )
                } else {
                    Text("正在准备或合并媒体流…")
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                }
            }

            Spacer()

            if viewModel.canPauseAll {
                Button("全部暂停", action: onPauseAll)
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .listRowBackground(palette.surface)
    }
}

#Preview {
    NavigationStack {
        TasksView(showsMenuButton: false)
    }
    .environment(AppRouter())
    .environment(AppEnvironment.preview)
}
