import PanKit
import SwiftUI

/// Channel / dialog media scanner and multi-select batch download screen.
struct TelegramChannelView: View {
    let channel: TelegramOpenResult
    @Bindable var viewModel: TelegramViewModel

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env

    @State private var feedbackTrigger: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            List {
                channelHeaderSection
                categoryAndScanSection
                mediaItemsSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .searchable(
                text: $viewModel.filterText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "按文件名、标题或正文筛选"
            )

            bottomDownloadBar
        }
        .background(palette.background.ignoresSafeArea())
        .navigationTitle(channel.title.isEmpty ? "频道媒体" : channel.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        viewModel.selectAllVisible()
                        feedbackTrigger += 1
                    } label: {
                        Label("全选当前列表", systemImage: "checkmark.circle")
                    }

                    Button {
                        viewModel.deselectAllVisible()
                        feedbackTrigger += 1
                    } label: {
                        Label("取消全选", systemImage: "circle")
                    }

                    Divider()

                    Button {
                        viewModel.startScan(kind: viewModel.selectedKind, limit: 100)
                    } label: {
                        Label("重新扫描当前分类", systemImage: "arrow.clockwise")
                    }
                    .disabled(viewModel.selectedKind == .post || viewModel.isScanning)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sensoryFeedback(Motion.Feedback.buttonTap, trigger: feedbackTrigger)
        .task(id: channel.sessionID) {
            if viewModel.selectedKind != .post && viewModel.currentScanResult == nil {
                viewModel.startScan(kind: viewModel.selectedKind, limit: 100)
            }
        }
        .onDisappear {
            viewModel.stopScan()
        }
    }

    private var channelHeaderSection: some View {
        Section {
            HStack(spacing: 12) {
                channelAvatar

                VStack(alignment: .leading, spacing: 4) {
                    Text(channel.title.isEmpty ? channel.url : channel.title)
                        .font(.headline)
                        .foregroundStyle(palette.text)
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        if !channel.username.isEmpty {
                            Text("@\(channel.username)")
                                .font(.caption)
                                .foregroundStyle(palette.accent)
                        }
                        if channel.members > 0 {
                            Text(TelegramViewModel.formatMemberCount(channel.members))
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }
                        if channel.noForwards {
                            Label("禁止转发", systemImage: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(palette.warning)
                        }
                    }

                    if !channel.about.isEmpty {
                        Text(channel.about)
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(2)
                    }
                }
            }
            .padding(.vertical, 4)
            .listRowBackground(palette.surface)

            if !channel.note.isEmpty {
                Label(channel.note, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .listRowBackground(palette.surface)
            }
        }
    }

    @ViewBuilder
    private var channelAvatar: some View {
        if let image = DataURIImageDecoder.decode(channel.avatarDataURI) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 48, height: 48)
                .clipShape(Circle())
        } else {
            Circle()
                .fill(palette.tintAccent)
                .frame(width: 48, height: 48)
                .overlay {
                    Image(systemName: channel.kind == "saved" ? "bookmark.fill" : "paperplane.fill")
                        .foregroundStyle(palette.accent)
                }
        }
    }

    private var categoryAndScanSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(viewModel.availableKinds, id: \.self) { kind in
                        let selected = viewModel.selectedKind == kind
                        let count = kind == .post
                            ? channel.postItems.count
                            : (channel.counts[kind.rawValue] ?? viewModel.itemsByKind[kind]?.count ?? 0)
                        Button {
                            feedbackTrigger += 1
                            Task {
                                await viewModel.switchKind(
                                    kind,
                                    animation: Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)
                                )
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: iconForKind(kind))
                                    .font(.caption)
                                Text(count > 0 ? "\(kind.displayName) \(count)" : kind.displayName)
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundStyle(selected ? palette.onAccent : palette.textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(selected ? palette.accent : palette.surface, in: Capsule())
                            .overlay(Capsule().stroke(selected ? Color.clear : palette.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))

            if viewModel.isScanning {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(viewModel.scanProgressNote.isEmpty ? "正在扫描媒体…" : viewModel.scanProgressNote)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                    Spacer()
                    Button("停止扫描") {
                        viewModel.stopScan()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.error)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .listRowBackground(palette.surface)
            }
        }
    }

    @ViewBuilder
    private var mediaItemsSection: some View {
        let items = viewModel.visibleItems
        Section {
            if items.isEmpty && !viewModel.isScanning {
                ContentUnavailableView {
                    Label(
                        viewModel.filterText.isEmpty ? "当前分类暂无媒体" : "没有匹配结果",
                        systemImage: iconForKind(viewModel.selectedKind)
                    )
                } description: {
                    Text(viewModel.filterText.isEmpty ? "可切换其他分类或点击重新扫描。" : "请尝试更换筛选关键字。")
                } actions: {
                    if viewModel.selectedKind != .post && viewModel.filterText.isEmpty {
                        Button("开始扫描") {
                            viewModel.startScan(kind: viewModel.selectedKind, limit: 100)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .listRowBackground(Color.clear)
            } else {
                ForEach(items) { item in
                    mediaItemRow(item)
                        .listRowBackground(palette.surface)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            feedbackTrigger += 1
                            viewModel.toggleSelection(itemID: item.id)
                        }
                }

                if let scan = viewModel.currentScanResult, !scan.done, !viewModel.isScanning {
                    Button {
                        let nextLimit = (viewModel.itemsByKind[viewModel.selectedKind]?.count ?? 0) + 100
                        viewModel.startScan(kind: viewModel.selectedKind, limit: nextLimit)
                    } label: {
                        HStack {
                            Spacer()
                            Label("继续扫描更多（已加载 \(scan.loaded)）", systemImage: "arrow.down.circle")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(palette.accent)
                            Spacer()
                        }
                    }
                    .listRowBackground(palette.surface)
                }
            }
        } header: {
            if !items.isEmpty {
                HStack {
                    Text("\(viewModel.selectedKind.displayName) · \(items.count) 项")
                        .font(AppTypography.sectionHeader)
                    Spacer()
                    let allSelected = items.allSatisfy { viewModel.selectedItemIDs.contains($0.id) }
                    Button(allSelected ? "取消全选" : "全选") {
                        feedbackTrigger += 1
                        if allSelected {
                            viewModel.deselectAllVisible()
                        } else {
                            viewModel.selectAllVisible()
                        }
                    }
                    .font(.caption.weight(.medium))
                }
            }
        }
    }

    private func mediaItemRow(_ item: TelegramMediaItem) -> some View {
        let isSelected = viewModel.selectedItemIDs.contains(item.id)
        let isQueued = viewModel.queuedItemIDs.contains(item.id)

        return HStack(spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isSelected ? palette.accent : palette.textQuaternary)

            itemThumbnail(item)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.text)
                    .lineLimit(2)

                if !item.caption.isEmpty && item.caption != item.title {
                    Text(item.caption)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                }

                HStack(spacing: 6) {
                    if item.sizeBytes > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                    }
                    if item.durationSeconds > 0 {
                        Text(formatDuration(item.durationSeconds))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                    }
                    if item.width > 0 && item.height > 0 {
                        Text("\(item.width)×\(item.height)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                    }
                    if isQueued {
                        Text("已加入队列")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.ok)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(palette.ok.opacity(0.14), in: Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func itemThumbnail(_ item: TelegramMediaItem) -> some View {
        if let image = DataURIImageDecoder.decode(item.thumbnailDataURI) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            RoundedRectangle(cornerRadius: 8)
                .fill(palette.subtle)
                .frame(width: 48, height: 48)
                .overlay {
                    Image(systemName: iconForKind(item.kind))
                        .foregroundStyle(palette.accent)
                }
        }
    }

    private var bottomDownloadBar: some View {
        VStack(spacing: 0) {
            Divider().overlay(palette.border)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(viewModel.selectedItemIDs.isEmpty ? "勾选要下载的媒体" : "已选 \(viewModel.selectedItemIDs.count) 项")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(palette.text)
                        .contentTransition(.numericText())
                        .animation(
                            Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                            value: viewModel.selectedItemIDs.count
                        )
                    if viewModel.selectedBytesTotal > 0 {
                        Text("预计 \(ByteCountFormatter.string(fromByteCount: viewModel.selectedBytesTotal, countStyle: .file))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                            .contentTransition(.numericText())
                            .animation(
                                Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                                value: viewModel.selectedBytesTotal
                            )
                    }
                }

                Spacer()

                Button {
                    downloadSelected()
                } label: {
                    HStack(spacing: 6) {
                        if viewModel.isAddingTasks {
                            ProgressView()
                                .tint(palette.onPrimary)
                        } else {
                            Image(systemName: "arrow.down.circle.fill")
                        }
                        Text("批量下载")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(viewModel.selectedItemIDs.isEmpty ? palette.textQuaternary : palette.onPrimary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(
                        viewModel.selectedItemIDs.isEmpty ? palette.subtle : palette.primary,
                        in: Capsule()
                    )
                }
                .buttonStyle(ClaudePressButtonStyle())
                .disabled(viewModel.selectedItemIDs.isEmpty || viewModel.isAddingTasks)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(palette.surface)
        }
    }

    private func downloadSelected() {
        feedbackTrigger += 1
        Task {
            do {
                if let result = try await viewModel.enqueueSelected() {
                    if !result.added.isEmpty {
                        env.activeTaskCount += result.added.count
                        let suffix = result.errors.isEmpty ? "" : "（\(result.errors.count) 项失败）"
                        router.showToast("已加入下载队列 \(result.added.count) 项\(suffix)")
                    } else if let firstError = result.errors.first {
                        router.showToast("添加失败：\(firstError)")
                    }
                }
            } catch {
                router.showToast("批量下载失败：\(error.localizedDescription)")
            }
        }
    }

    private func iconForKind(_ kind: TelegramMediaKind) -> String {
        switch kind {
        case .post: return "text.bubble"
        case .video: return "film"
        case .audio: return "music.note"
        case .voice: return "waveform"
        case .round: return "video.circle"
        case .file: return "doc"
        }
    }

    private func formatDuration(_ seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
