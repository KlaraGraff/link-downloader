import CoreKit
import SwiftUI

/// Native collection / playlist / Bilibili multi-source episode picker sheet (WO-05).
struct EpisodePickerSheet: View {
    let sheet: PlaylistSheet
    let existingURLs: Set<String>
    let isSwitchingSource: Bool
    let onSwitchSource: (String) -> Void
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

    private static let resolutionChoices: [(Int, String)] = [
        (0, "最高"),
        (1080, "1080p"),
        (720, "720p"),
        (480, "480p")
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if sheet.sources.count > 1 {
                    sourceBar
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }

                quickSelectionBar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)

                episodeList

                bottomActionPanel
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle(sheet.label.isEmpty ? "选集" : sheet.label)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索标题或分集名称")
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

    private var sourceBar: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(sheet.sources) { source in
                    Button {
                        guard source.key != sheet.activeSource else { return }
                        onSwitchSource(source.key)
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
                    if isSwitchingSource {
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
            .disabled(isSwitchingSource)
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
                if sheet.currentIndex >= 0 {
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
        List {
            if !sheet.title.isEmpty || !sheet.summary.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(sheet.kind.isEmpty ? "合集" : sheet.kind)：\(sheet.title.isEmpty ? "未命名" : sheet.title)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.text)
                        Text(headerSubtitle)
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
                }
            }

            if visibleEntries.isEmpty {
                ContentUnavailableView(
                    searchText.isEmpty ? "当前列表暂无视频" : "没有匹配的视频",
                    systemImage: searchText.isEmpty ? "list.bullet" : "magnifyingglass"
                )
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(Array(visibleEntries.enumerated()), id: \.element.id) { idx, entry in
                        if shouldShowGroupHeader(at: idx) {
                            groupHeaderRow(for: entry)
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
    private func groupHeaderRow(for entry: EpisodeEntry) -> some View {
        let groupItems = visibleEntries.filter {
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

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(
                        !selectable ? palette.textQuaternary : (isSelected ? palette.accent : palette.textTertiary)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(displayTitle(for: entry))
                        .font(.subheadline)
                        .foregroundStyle(selectable ? palette.text : palette.textTertiary)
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
            Divider().overlay(palette.border)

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
                onSubmit(ordered, autoDownload, targetMaxResolution)
                dismiss()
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
                .foregroundStyle(pickedByURL.isEmpty ? palette.textTertiary : palette.onAccent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    pickedByURL.isEmpty ? palette.subtle : palette.accent,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
            }
            .buttonStyle(ClaudePressButtonStyle())
            .disabled(pickedByURL.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .padding(.top, 6)
        .background(palette.surface)
        .animation(Motion.resolve(Motion.sheetTransition, reduceMotion: reduceMotion), value: autoDownload)
    }

    private func chipButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.caption.weight(.medium))
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(palette.surface, in: Capsule())
            .overlay(Capsule().stroke(palette.borderStrong, lineWidth: 1))
            .buttonStyle(.plain)
    }

    // MARK: - Helpers

    private var visibleEntries: [EpisodeEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sheet.entries }
        return sheet.entries.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.groupTitle.localizedCaseInsensitiveContains(query)
        }
    }

    private var currentSourceTitle: String {
        if isSwitchingSource { return "正在读取列表…" }
        if let active = sheet.sources.first(where: { $0.key == sheet.activeSource }) {
            return "\(active.label)（\(sheet.entries.count) 个）"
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

    private func shouldShowGroupHeader(at idx: Int) -> Bool {
        let entry = visibleEntries[idx]
        guard !entry.groupTitle.isEmpty else { return false }
        if idx == 0 { return true }
        let prev = visibleEntries[idx - 1]
        return prev.episodeNumber != entry.episodeNumber || prev.groupTitle.isEmpty
    }

    private func isSelectable(_ entry: EpisodeEntry) -> Bool {
        !entry.isInvalid && entry.index != sheet.currentIndex && !existingURLs.contains(entry.url)
    }

    private func displayTitle(for entry: EpisodeEntry) -> String {
        if !entry.groupTitle.isEmpty {
            return entry.title
        }
        let number = entry.episodeNumber > 0 ? entry.episodeNumber : (entry.index + 1)
        return "\(number). \(entry.title)"
    }

    private func metadataParts(for entry: EpisodeEntry, isCurrent: Bool, alreadyAdded: Bool) -> [String] {
        var parts: [String] = []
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
