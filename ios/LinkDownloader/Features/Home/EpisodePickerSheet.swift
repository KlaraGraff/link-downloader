import CoreKit
import SwiftUI

/// Native collection / playlist / Bilibili multi-source episode picker sheet (WO-05).
struct EpisodePickerSheet: View {
    let list: EpisodeList
    let existingURLs: Set<String>
    let loginViewModel: LoginViewModel
    let onSubmit: ([EpisodeEntry], Bool, Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Tracks selected episodes keyed by URL along with source key so selections survive source switches.
    @State private var pickedByURL: [String: (sourceKey: String, entry: EpisodeEntry)] = [:]
    @State private var searchText: String = ""
    @State private var autoDownload: Bool = true
    @State private var targetMaxResolution: Int = 0
    @State private var tapFeedbackCount: Int = 0
    /// The folder to go back to after another kind of favourites was shown.
    @State private var lastFolder = ""
    @State private var humanCheck: HumanCheck?

    private struct HumanCheck: Identifiable {
        let preset: WebLoginSitePreset
        let url: URL
        var id: URL { url }
    }

    private var sheet: PlaylistSheet { list.sheet }

    private static let resolutionChoices: [(Int, String)] = [
        (0, "最高"),
        (1080, "1080p"),
        (720, "720p"),
        (480, "480p")
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    if list.isPrivate, kinds.count > 1 { kindPicker }
                    if choices.count > 1 { sourceBar }
                    if list.isPaged, !list.isBusy { progressBar }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                if !list.isSongs {
                    quickSelectionBar
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }

                episodeList
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !list.isSongs || !pickedByURL.isEmpty { bottomActionPanel }
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle(list.isPrivate ? "我的抖音收藏夹" : sheet.label.isEmpty ? "选集" : sheet.label)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: list.isSongs ? "搜索曲名或作者" : "搜索标题或分集名称")
            .onChange(of: list.source) { old, _ in
                if old.hasPrefix("dyfolder:") { lastFolder = old }
                if list.isPrivate || list.isProfile { searchText = "" }
            }
            .onAppear { autoDownload = !list.isPrivate && !sheet.extra.isLocalCatalog }
            .sheet(item: $humanCheck) { check in
                WebLoginSheet(
                    preset: check.preset,
                    clearExistingCookies: false,
                    viewModel: loginViewModel,
                    verificationURL: check.url,
                    onVerified: { cookies in
                        try await list.humanCheckDone(site: check.preset.site, cookiesByDomain: cookies)
                    }
                )
                .presentationDetents([.large])
            }
            .sensoryFeedback(Motion.Feedback.buttonTap, trigger: tapFeedbackCount)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
    }

    // MARK: - Subviews

    private var kinds: [String] {
        sheet.sources.reduce(into: []) { if !$0.contains($1.kind) { $0.append($1.kind) } }
    }

    /// The sources in the menu: of private favourites only those of the chosen kind.
    private var choices: [EpisodeSource] {
        list.isPrivate ? sheet.sources.filter { $0.kind == list.rowKind } : sheet.sources
    }

    private var kindPicker: some View {
        Picker("分类", selection: Binding(get: { list.rowKind }, set: { kind in
            let rows = sheet.sources.filter { $0.kind == kind }
            guard let target = rows.first(where: { $0.key == lastFolder }) ?? rows.first else { return }
            Task { await list.switchSource(to: target.key) }
        })) {
            ForEach(kinds, id: \.self) { Text($0).tag($0) }
        }
        .pickerStyle(.segmented)
        .disabled(list.isBusy)
    }

    @ViewBuilder
    private var progressBar: some View {
        let total = list.progressTotal
        let next = list.cursor?.next ?? 0
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text("已读 \(sheet.entries.count)" + (total > 0 ? " / \(total)" : ""))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textSecondary)
                if list.isReading {
                    ProgressView().controlSize(.small)
                    chipButton("停止读取") { list.stop() }
                } else if next == 1 {
                    chipButton("重试") { list.read(.page) }
                } else if next > 1 {
                    chipButton(list.isSeries ? "快速查找" : "继续读") { list.read(list.isSeries ? .quick : .page) }
                    chipButton("读取剩余全部") { list.read(.all) }
                } else if let check = neededCheck {
                    chipButton("去验证") { humanCheck = check }
                }
            }
        }
        let message = list.message.isEmpty ? list.cursor?.note ?? "" : list.message
        if !message.isEmpty || list.isSongs {
            Text(message.isEmpty ? "仅展示曲目信息" : message)
                .font(.caption)
                .foregroundStyle(palette.textTertiary)
        }
    }

    private var neededCheck: HumanCheck? {
        let site = list.isKuaishou ? "kuaishou.com" : "douyin.com"
        guard let address = list.cursor?.verifyURL, let url = URL(string: address), url.scheme == "https",
              let preset = LoginViewModel.sitePresets.first(where: { $0.site == site }) else { return nil }
        return HumanCheck(preset: preset, url: url)
    }

    private var sourceBar: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(choices) { source in
                    Button {
                        guard source.key != sheet.activeSource else { return }
                        Task { await list.switchSource(to: source.key) }
                    } label: {
                        HStack {
                            Text(source.count > 0 ? "\(source.label)（\(source.count)）" : source.label)
                            if source.key == sheet.activeSource {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "list.bullet.rectangle")
                        .foregroundStyle(palette.accent)
                    Text(currentSourceTitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                    Spacer()
                    if list.isBusy {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(palette.border, lineWidth: 1)
                )
            }
            .disabled(list.isBusy)
        }
    }

    private var quickSelectionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chipButton("全选") {
                    for entry in visibleEntries where isSelectable(entry) {
                        pickedByURL[entry.url] = (sheet.activeSource, entry)
                    }
                    tapFeedbackCount += 1
                }
                chipButton("全不选") {
                    pickedByURL.removeAll()
                    tapFeedbackCount += 1
                }
                chipButton("反选") {
                    for entry in visibleEntries where isSelectable(entry) {
                        if pickedByURL[entry.url] != nil {
                            pickedByURL.removeValue(forKey: entry.url)
                        } else {
                            pickedByURL[entry.url] = (sheet.activeSource, entry)
                        }
                    }
                    tapFeedbackCount += 1
                }
                if list.canSelectFollowing {
                    chipButton("当前之后") {
                        for entry in sheet.entries where isSelectable(entry) {
                            if entry.index > sheet.currentIndex {
                                pickedByURL[entry.url] = (sheet.activeSource, entry)
                            } else {
                                pickedByURL.removeValue(forKey: entry.url)
                            }
                        }
                        tapFeedbackCount += 1
                    }
                }

                Spacer(minLength: 4)

                Text("已选 \(pickedByURL.count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.accent)
                    .contentTransition(.numericText())
                    .animation(
                        Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                        value: pickedByURL.count
                    )
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(palette.tintAccent, in: Capsule())
            }
        }
    }

    private var episodeList: some View {
        let rows = visibleEntries // once: a long list is slow to search
        return List {
            if !list.isPrivate, !sheet.title.isEmpty || !sheet.summary.isEmpty || !sheet.extra.note.isEmpty {
                Section {
                    HStack(spacing: 10) {
                        if list.isProfile { EpisodeThumbnail(address: sheet.extra.avatar, isAvatar: true) }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(sheet.kind.isEmpty ? "合集" : sheet.kind)：\(sheet.title.isEmpty ? "未命名" : sheet.title)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.text)
                            Text(headerSubtitle)
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                            if !sheet.extra.note.isEmpty, sheet.extra.note != list.cursor?.note {
                                Text(sheet.extra.note)
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                            let paid = EpisodeRows.paidPart(sheet.entries)
                            if !paid.isEmpty {
                                Text(list.isKuaishou
                                    ? "\(paid)是付费内容，无法下载"
                                    : "\(paid)是付费内容，软件下不了，付费、看广告解锁以后也只能在抖音里看")
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
                }
            }

            if rows.isEmpty, list.isBusy {
                ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
            } else if rows.isEmpty, searchText.isEmpty, !list.message.isEmpty || list.cursor?.note.isEmpty == false {
                EmptyView() // the reason is above the list
            } else if rows.isEmpty {
                ContentUnavailableView(
                    searchText.isEmpty ? "这个列表暂时没有可查看的作品" : "没有匹配的标题",
                    systemImage: searchText.isEmpty ? "list.bullet" : "magnifyingglass"
                )
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { idx, entry in
                        if shouldShowGroupHeader(at: idx, in: rows) {
                            groupHeaderRow(for: entry, in: rows)
                        }
                        episodeRow(entry)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func groupHeaderRow(for entry: EpisodeEntry, in rows: [EpisodeEntry]) -> some View {
        let groupItems = rows.filter {
            $0.episodeNumber == entry.episodeNumber && !$0.groupTitle.isEmpty && isSelectable($0)
        }
        let allSelected = !groupItems.isEmpty && groupItems.allSatisfy { pickedByURL[$0.url] != nil }

        Button {
            for item in groupItems {
                if allSelected {
                    pickedByURL.removeValue(forKey: item.url)
                } else {
                    pickedByURL[item.url] = (sheet.activeSource, item)
                }
            }
            tapFeedbackCount += 1
        } label: {
            HStack {
                Text("\(entry.episodeNumber). \(entry.groupTitle)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.text)
                    .lineLimit(2)
                Spacer()
                Text(allSelected ? "取消整集" : "全选分P")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.accent)
            }
        }
        .disabled(groupItems.isEmpty)
        .listRowBackground(palette.subtle)
    }

    private func episodeRow(_ entry: EpisodeEntry) -> some View {
        let selectable = isSelectable(entry)
        let isSelected = pickedByURL[entry.url] != nil
        let isCurrent = entry.index == sheet.currentIndex
        let alreadyAdded = existingURLs.contains(entry.url)

        return Button {
            guard selectable else { return }
            if isSelected {
                pickedByURL.removeValue(forKey: entry.url)
            } else {
                pickedByURL[entry.url] = (sheet.activeSource, entry)
            }
            tapFeedbackCount += 1
        } label: {
            HStack(spacing: 12) {
                if !entry.groupTitle.isEmpty {
                    Spacer().frame(width: 8)
                }

                if !entry.extra.isMetadataOnly {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(
                            !selectable ? palette.textQuaternary : (isSelected ? palette.accent : palette.textTertiary)
                        )
                }
                // Pictures of private favourites are not loaded.
                if !list.isPrivate, !entry.extra.thumbnail.isEmpty {
                    EpisodeThumbnail(address: entry.extra.thumbnail, isAvatar: false)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(displayTitle(for: entry))
                        .font(.subheadline)
                        .foregroundStyle(selectable || entry.extra.isMetadataOnly ? palette.text : palette.textTertiary)
                        .lineLimit(2)

                    let meta = metadataParts(for: entry, isCurrent: isCurrent, alreadyAdded: alreadyAdded)
                    if !meta.isEmpty {
                        Text(meta.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!selectable)
        .listRowBackground(isSelected ? palette.tintAccent : palette.surface)
    }

    private var bottomActionPanel: some View {
        VStack(spacing: 10) {
            Toggle("解析完自动下载", isOn: $autoDownload)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(palette.text)

            if autoDownload {
                Picker("目标清晰度", selection: $targetMaxResolution) {
                    ForEach(Self.resolutionChoices, id: \.0) { value, label in
                        Text(label).tag(value)
                    }
                }
                .pickerStyle(.segmented)
                .transition(.opacity)
            }

            Button {
                let ordered = orderedPickedEntries()
                guard !ordered.isEmpty else { return }
                Task {
                    guard await list.confirmAccount() else { return }
                    onSubmit(ordered, autoDownload, targetMaxResolution)
                    dismiss()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: autoDownload ? "arrow.down.circle.fill" : "plus.circle.fill")
                    Text(pickedByURL.isEmpty ? "请先勾选要解析的视频" : "加入解析（\(pickedByURL.count)）")
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(
                            Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                            value: pickedByURL.count
                        )
                }
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 14))
            .controlSize(.large)
            .tint(palette.accent)
            .disabled(pickedByURL.isEmpty || list.isBusy)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .padding(.top, 10)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider().overlay(palette.border)
        }
        .animation(Motion.resolve(Motion.sheetTransition, reduceMotion: reduceMotion), value: autoDownload)
    }

    private func chipButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.caption.weight(.medium))
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(palette.textSecondary)
    }

    // MARK: - Helpers

    private var visibleEntries: [EpisodeEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sheet.entries }
        return sheet.entries.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.groupTitle.localizedCaseInsensitiveContains(query)
                || $0.extra.subtitle.localizedCaseInsensitiveContains(query)
                || $0.extra.episode.localizedCaseInsensitiveContains(query)
        }
    }

    private var currentSourceTitle: String {
        if list.isBusy { return "正在读取列表…" }
        if let active = sheet.sources.first(where: { $0.key == sheet.activeSource }) {
            return list.isPaged ? active.label : "\(active.label)（\(sheet.entries.count) 个）"
        }
        return "选择来源（\(sheet.entries.count) 个）"
    }

    private var headerSubtitle: String {
        var parts: [String] = []
        if !sheet.platform.isEmpty { parts.append(sheet.platform) }
        if !sheet.uploader.isEmpty { parts.append(sheet.uploader) }
        if sheet.episodeCount > 0 && sheet.entries.contains(where: { !$0.groupTitle.isEmpty }) {
            parts.append("\(sheet.episodeCount) 集 · 展开共 \(sheet.entries.count) 个分P")
        } else {
            parts.append("共 \(sheet.entries.count) 个")
        }
        if !sheet.summary.isEmpty { parts.append(sheet.summary) }
        return parts.joined(separator: " · ")
    }

    private func shouldShowGroupHeader(at idx: Int, in rows: [EpisodeEntry]) -> Bool {
        let entry = rows[idx]
        guard !entry.groupTitle.isEmpty else { return false }
        if idx == 0 { return true }
        let prev = rows[idx - 1]
        return prev.episodeNumber != entry.episodeNumber || prev.groupTitle.isEmpty
    }

    private func isSelectable(_ entry: EpisodeEntry) -> Bool {
        !list.isBusy && !entry.isOff && entry.index != sheet.currentIndex && !existingURLs.contains(entry.url)
    }

    private func displayTitle(for entry: EpisodeEntry) -> String {
        EpisodeRows.title(of: entry, kind: list.rowKind)
    }

    private func metadataParts(for entry: EpisodeEntry, isCurrent: Bool, alreadyAdded: Bool) -> [String] {
        var parts: [String] = []
        if entry.extra.isPaid { parts.append("付费") }
        if list.isPrivate, ["音乐", "合集", "短剧"].contains(list.rowKind) {
            parts.append(list.rowKind)
        } else if entry.extra.isImage {
            parts.append("图文")
        } else if list.isPrivate || list.isProfile {
            parts.append("视频")
        }
        parts += [entry.extra.subtitle, entry.extra.date].filter { !$0.isEmpty }
        let dur = HomeFormatting.duration(entry.durationSeconds)
        if !dur.isEmpty { parts.append(dur) }
        if isCurrent { parts.append("▶ 当前") }
        if alreadyAdded { parts.append("已在列表里") }
        if entry.isInvalid { parts.append("已失效") }
        return parts
    }

    private func orderedPickedEntries() -> [EpisodeEntry] {
        let sourceOrder = sheet.sources.map(\.key)
        return pickedByURL.values
            .sorted { lhs, rhs in
                let li = sourceOrder.firstIndex(of: lhs.sourceKey) ?? Int.max
                let ri = sourceOrder.firstIndex(of: rhs.sourceKey) ?? Int.max
                if li != ri { return li < ri }
                return lhs.entry.index < rhs.entry.index
            }
            .map(\.entry)
    }
}
