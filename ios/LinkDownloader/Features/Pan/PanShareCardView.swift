import PanKit
import SwiftUI

/// Interactive Pan share card with password entry, lazy tree browsing, tri-state checkboxes,
/// in-folder search (`listTree`), temporary staging notice (`stageNote`), and batch enqueue.
struct PanShareCardView: View {
    let share: PanShareSessionModel
    @Bindable var viewModel: PanViewModel
    let onOpenAccounts: () -> Void
    let onTasksAdded: (PanAddTasksResult) -> Void

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppRouter.self) private var router

    @State private var passwordDraft: String = ""
    @State private var searchDraft: String = ""
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var feedbackTrigger: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            cardHeader

            if share.isLoading {
                HStack(spacing: 10) {
                    SparkMark(size: 22, busy: true)
                    Text("正在打开\(share.link.providerName)分享…")
                        .font(.subheadline)
                        .foregroundStyle(palette.textSecondary)
                }
                .padding(.vertical, 8)
            } else if share.needPassword {
                passwordPromptSection
            } else if let error = share.errorMessage, share.rootNodes.isEmpty {
                errorSection(error)
            } else {
                fileBrowserSection
            }
        }
        .padding(16)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(palette.border, lineWidth: 1)
        )
        .sensoryFeedback(Motion.Feedback.buttonTap, trigger: feedbackTrigger)
        .onAppear {
            passwordDraft = share.passwordInput
            searchDraft = share.searchQuery
        }
    }

    private var cardHeader: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: iconForProvider(share.link.provider))
                .font(.title3)
                .foregroundStyle(palette.accent)
                .frame(width: 28, height: 28)
                .background(palette.tintAccent, in: RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 3) {
                Text(share.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.text)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    Text(share.link.providerName)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.tintAccent, in: Capsule())

                    if !share.entries.isEmpty {
                        Text("\(share.entries.count) 项")
                            .font(.caption2)
                            .foregroundStyle(palette.textTertiary)
                    }
                }
            }

            Spacer(minLength: 4)

            Button {
                Task {
                    await viewModel.closeShare(
                        shareID: share.id,
                        animation: Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)
                    )
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(palette.textQuaternary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭此分享卡片")
        }
    }

    private var passwordPromptSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("该分享需要输入\(share.passwordLabel)")
                .font(.subheadline)
                .foregroundStyle(palette.textSecondary)

            if share.wrongPassword {
                Label("\(share.passwordLabel)不正确，请重新输入", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(palette.error)
            }

            HStack(spacing: 8) {
                TextField("输入\(share.passwordLabel)", text: $passwordDraft)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { submitPassword() }

                Button("解锁") {
                    submitPassword()
                }
                .buttonStyle(.borderedProminent)
                .disabled(passwordDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
    }

    private func errorSection(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .foregroundStyle(palette.error)

            Button("重新打开") {
                Task {
                    await viewModel.submitPassword(shareID: share.id, password: share.passwordInput)
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.error.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var fileBrowserSection: some View {
        let visible = viewModel.visibleNodes(for: share)
        let summary = viewModel.selectedSummary(for: share)

        return VStack(alignment: .leading, spacing: 10) {
            // In-directory filename search
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(palette.textTertiary)
                TextField("在分享目录内搜索文件名…", text: $searchDraft)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: searchDraft) { _, newQuery in
                        searchDebounceTask?.cancel()
                        searchDebounceTask = Task {
                            try? await Task.sleep(nanoseconds: 220_000_000)
                            guard !Task.isCancelled else { return }
                            await viewModel.searchInShare(shareID: share.id, query: newQuery)
                        }
                    }

                if share.isSearchingTree {
                    ProgressView()
                        .controlSize(.small)
                } else if !searchDraft.isEmpty {
                    Button {
                        searchDraft = ""
                        Task { await viewModel.searchInShare(shareID: share.id, query: "") }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(palette.textQuaternary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 10))

            if !share.treeSearchNote.isEmpty {
                Text(share.treeSearchNote)
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
            }
            if !share.isSearchingTree, !share.trimmedLowerQuery.isEmpty {
                let hits = viewModel.searchHitCount(for: share)
                HStack(spacing: 10) {
                    Text("找到 \(hits) 个匹配项")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                    Spacer()
                    if hits > 0 {
                        Button("仅勾匹配项") {
                            feedbackTrigger += 1
                            Task { await viewModel.selectOnlySearchMatches(shareID: share.id) }
                        }
                        .font(.caption.weight(.medium))
                    }
                }
            }

            // Selection action strip
            HStack(spacing: 12) {
                Button("全选") {
                    feedbackTrigger += 1
                    Task { await viewModel.setAllSelection(shareID: share.id, selected: true) }
                }
                .font(.caption.weight(.medium))

                Button("取消全选") {
                    feedbackTrigger += 1
                    Task { await viewModel.setAllSelection(shareID: share.id, selected: false) }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.textSecondary)

                Spacer()

                Text(selectionSummaryLabel(summary))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textTertiary)
                    .contentTransition(.numericText())
                    .animation(
                        Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                        value: "\(summary.count)-\(summary.knownBytes)"
                    )
            }

            Divider().overlay(palette.border)

            // Lazy directory tree rows
            if visible.isEmpty {
                if share.trimmedLowerQuery.isEmpty {
                    ContentUnavailableView("目录为空", systemImage: "folder")
                        .padding(.vertical, 8)
                } else {
                    ContentUnavailableView.search(text: share.searchQuery)
                        .padding(.vertical, 8)
                }
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(visible) { node in
                        treeNodeRow(node)
                        if node.id != visible.last?.id {
                            Divider()
                                .overlay(palette.border.opacity(0.6))
                                .padding(.leading, CGFloat(node.depth) * 18 + 34)
                        }
                    }
                }
            }

            // Stage space reminder (temporary save notice)
            if !share.stageNote.text.isEmpty {
                stageNoticeBanner(share.stageNote)
            }

            // Download note if any
            if !share.downloadNote.isEmpty {
                Label(share.downloadNote, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }

            if let error = share.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(palette.error)
            }

            // Batch enqueue bar
            HStack(spacing: 10) {
                if share.isAddingTasks {
                    ProgressView()
                        .controlSize(.small)
                    Text(share.addProgressNote.isEmpty ? "正在加入下载队列…" : share.addProgressNote)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                    Spacer()
                } else {
                    Button {
                        enqueueSelected()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.circle.fill")
                            Text(summary.count > 0 ? "下载已选 \(summary.count) 项" : "请先勾选文件")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .contentTransition(.numericText())
                                .animation(
                                    Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                                    value: summary.count
                                )
                        }
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(summary.count > 0 ? palette.onPrimary : palette.textTertiary)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.roundedRectangle(radius: 12))
                    .controlSize(.large)
                    .tint(palette.primary)
                    .disabled(summary.count == 0 || share.isAddingTasks)
                }
            }
            .padding(.top, 2)
        }
    }

    private func treeNodeRow(_ node: PanTreeNode) -> some View {
        HStack(spacing: 8) {
            // Tri-state checkbox
            Button {
                feedbackTrigger += 1
                Task { await viewModel.toggleCheck(shareID: share.id, nodeID: node.id) }
            } label: {
                Image(systemName: checkboxSymbol(for: node.checkState))
                    .font(.body)
                    .foregroundStyle(node.checkState == .off ? palette.textQuaternary : palette.accent)
                    .frame(width: 24, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(node.name) 勾选状态")

            // Disclosure chevron for folders
            if node.isDirectory {
                Button {
                    feedbackTrigger += 1
                    Task {
                        await viewModel.toggleExpand(
                            shareID: share.id,
                            nodeID: node.id,
                            animation: Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)
                        )
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.textTertiary)
                            .frame(width: 12)
                            .rotationEffect(.degrees(node.isExpanded ? 90 : 0))

                        Image(systemName: node.isExpanded ? "folder.fill" : "folder")
                            .font(.subheadline)
                            .foregroundStyle(palette.brand)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(node.name)
                                .font(.subheadline)
                                .foregroundStyle(palette.text)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            if node.isLoading && !node.loadNote.isEmpty {
                                Text(node.loadNote)
                                    .font(.caption2)
                                    .foregroundStyle(palette.textTertiary)
                            }
                        }

                        Spacer(minLength: 4)

                        if node.isLoading {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    feedbackTrigger += 1
                    Task { await viewModel.toggleCheck(shareID: share.id, nodeID: node.id) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: iconForFile(node.name))
                            .font(.subheadline)
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 18)

                        Text(node.name)
                            .font(.subheadline)
                            .foregroundStyle(palette.text)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        Spacer(minLength: 4)

                        if node.sizeBytes >= 0 {
                            Text(node.sizeBytes.formatted(.byteCount(style: .file)))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(palette.textTertiary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, CGFloat(min(node.depth, 6)) * 18)
        .padding(.vertical, 8)
    }

    private func stageNoticeBanner(_ note: PanStageNote) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: note.warning ? "exclamationmark.triangle.fill" : "externaldrive.badge.timemachine")
                .font(.caption)
                .foregroundStyle(note.warning ? palette.warning : palette.info)

            Text(note.text)
                .font(.caption)
                .foregroundStyle(note.warning ? palette.warning : palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if note.needsLogin {
                Button("去登录") {
                    onOpenAccounts()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(10)
        .background(
            (note.warning ? palette.warning : palette.info).opacity(0.10),
            in: RoundedRectangle(cornerRadius: 10)
        )
    }

    // MARK: - Helpers

    private func submitPassword() {
        let pwd = passwordDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pwd.isEmpty else { return }
        feedbackTrigger += 1
        Task { await viewModel.submitPassword(shareID: share.id, password: pwd) }
    }

    private func enqueueSelected() {
        feedbackTrigger += 1
        Task {
            do {
                if let result = try await viewModel.enqueueSelected(shareID: share.id) {
                    onTasksAdded(result)
                }
            } catch {
                router.showToast("加入队列失败：\(error.localizedDescription)")
            }
        }
    }

    private func checkboxSymbol(for state: PanTriCheckState) -> String {
        switch state {
        case .off: return "circle"
        case .mixed: return "minus.circle.fill"
        case .on: return "checkmark.circle.fill"
        }
    }

    private func selectionSummaryLabel(_ summary: (count: Int, knownBytes: Int64, unknownFolders: Int)) -> String {
        guard summary.count > 0 else { return "未选择" }
        var parts = ["已选 \(summary.count) 项"]
        if summary.knownBytes > 0 {
            let formatted = summary.knownBytes.formatted(.byteCount(style: .file))
            parts.append(summary.unknownFolders > 0 ? "\(formatted)+" : formatted)
        } else if summary.unknownFolders > 0 {
            parts.append("含未展开文件夹")
        }
        return parts.joined(separator: " · ")
    }

    private func iconForProvider(_ provider: PanProvider) -> String {
        switch provider {
        case .baidu: return "cloud"
        case .quark: return "bolt.circle"
        case .cloud123: return "externaldrive.connected.to.line.below"
        case .mega: return "m.circle"
        case .pikpak: return "p.circle"
        case .torrent: return "arrow.triangle.branch"
        case .direct: return "link"
        case .telegram: return "paperplane"
        }
    }

    private func iconForFile(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "mkv", "mov", "avi", "flv", "ts", "webm": return "film"
        case "mp3", "flac", "aac", "m4a", "wav", "ogg": return "music.note"
        case "jpg", "jpeg", "png", "webp", "gif", "heic": return "photo"
        case "zip", "rar", "7z", "tar", "gz": return "archivebox"
        case "pdf", "txt", "md", "doc", "docx": return "doc.text"
        default: return "doc"
        }
    }
}
