import CoreKit
import SwiftUI

/// Single parsed link card on HomeView, observing only its own `@Observable HomeResultCard` (WO-05).
struct ResultCardView: View {
    let card: HomeResultCard
    @Binding var downloadDefaults: DownloadFlags

    let onOpenQualityPicker: () -> Void
    let onOpenGalleryPicker: () -> Void
    let onOpenClipSheet: () -> Void
    let onOpenCommentsSheet: () -> Void
    let onOpenCollection: (String) -> Void
    let onOpenPlaylist: (PlaylistSheet) -> Void
    let onSaveCover: () -> Void
    let onDownload: () -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void
    let onOpenLogin: () -> Void
    let onOpenSettings: () -> Void
    let onOpenHelp: () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var downloadTapCount: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch card.state {
            case .parsing(let waitingInQueue, let note):
                parsingContent(waitingInQueue: waitingInQueue, note: note)
            case .video(let media, let selectedOptionIndex, let pickedImages):
                videoContent(media: media, selectedOptionIndex: selectedOptionIndex, pickedImages: pickedImages)
            case .playlist(let sheet):
                playlistContent(sheet: sheet)
            case .error(let errorInfo):
                errorContent(info: errorInfo)
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
        .shadow(color: .black.opacity(palette.isDark ? 0.18 : 0.04), radius: 8, y: 2)
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: card.state)
        .sensoryFeedback(Motion.Feedback.buttonTap, trigger: downloadTapCount)
    }

    // MARK: - Parsing State

    private func parsingContent(waitingInQueue: Bool, note: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.subtle)
                    .frame(width: 112, height: 64)
                    .overlay {
                        SparkMark(size: 30, busy: true)
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(palette.border, lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 5) {
                    Text(card.sourceURL)
                        .font(.subheadline)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)

                    Text(parsingStatusText(waitingInQueue: waitingInQueue, note: note))
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(2)
                }

                Spacer(minLength: 0)
            }

            HStack {
                Spacer()
                Button(role: .destructive, action: onRemove) {
                    Text("取消")
                        .font(.subheadline)
                        .foregroundStyle(palette.textSecondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func parsingStatusText(waitingInQueue: Bool, note: String) -> String {
        if waitingInQueue {
            return note.isEmpty ? "排队中（需逐个解析）" : note
        }
        return note.isEmpty ? "正在解析链接信息…" : note
    }

    // MARK: - Video / Gallery Success State

    private func videoContent(
        media: ParsedMedia,
        selectedOptionIndex: Int,
        pickedImages: Set<Int>?
    ) -> some View {
        let selectedOption = media.options.indices.contains(selectedOptionIndex)
            ? media.options[selectedOptionIndex]
            : media.options.first

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                coverThumbnail(media: media)

                VStack(alignment: .leading, spacing: 5) {
                    Text(media.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.text)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        if !media.platform.isEmpty {
                            platformBadge(media.platform)
                        }
                        if media.isGallery {
                            pillBadge("图文", foreground: palette.info, background: palette.info.opacity(0.14))
                        }
                        let meta = metadataLine(for: media)
                        if !meta.isEmpty {
                            Text(meta)
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 0)
            }

            // Status & feature shortcut chips
            if hasInfoChips(for: media) {
                FlowChipLayout(spacing: 6) {
                    if !media.historyHits.isEmpty {
                        let qualities = Array(NSOrderedSet(array: media.historyHits.map(\.quality)).compactMap { $0 as? String })
                            .filter { !$0.isEmpty }
                        let suffix = qualities.isEmpty
                            ? "已下载过"
                            : "✓ 已下载 " + qualities.prefix(2).joined(separator: "、") + (qualities.count > 2 ? " 等 \(qualities.count) 个" : "")
                        pillBadge(suffix, foreground: palette.ok, background: palette.ok.opacity(0.14))
                    }

                    if !media.subtitles.isEmpty {
                        pillBadge(
                            "字幕 " + media.subtitles.prefix(3).joined(separator: "/"),
                            foreground: palette.info,
                            background: palette.info.opacity(0.14)
                        )
                    }

                    if media.hasDanmaku {
                        pillBadge(
                            downloadDefaults.danmaku ? "弹幕版" : "有弹幕",
                            foreground: palette.accent,
                            background: palette.tintAccent
                        )
                    }

                    if HomeFormatting.supportsComments(platform: media.platform, url: media.sourceURL) {
                        Button(action: onOpenCommentsSheet) {
                            HStack(spacing: 4) {
                                Image(systemName: "text.bubble")
                                Text(media.commentCount > 0 ? "评论 \(HomeFormatting.count(media.commentCount))" : "评论导出")
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(palette.borderStrong, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    if let collection = media.collection {
                        Button {
                            onOpenCollection(media.key)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "list.bullet")
                                Text(collectionChipLabel(collection))
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(palette.borderStrong, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Gallery preview strip (multi-image posts)
            if media.galleryImages.count > 1 {
                galleryStrip(media: media, pickedImages: pickedImages)
            }

            // Quality selector row button
            if let selectedOption {
                Button(action: onOpenQualityPicker) {
                    HStack(spacing: 8) {
                        Text(HomeFormatting.optionDisplayLabel(option: selectedOption, media: media, pickedImages: pickedImages))
                            .font(.subheadline)
                            .foregroundStyle(palette.text)
                            .lineLimit(1)
                        Spacer()
                        if let size = selectedOption.sizeBytes, size > 0 {
                            Text(HomeFormatting.bytes(size))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(palette.textTertiary)
                        }
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textTertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(palette.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(palette.borderStrong, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("选择清晰度")
            }

            // Quick inline toggles for subtitles / cover / danmaku
            quickFlagsBar(media: media)

            if !media.lockedFormatsNote.isEmpty {
                Button(action: onOpenLogin) {
                    HStack(spacing: 4) {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                        Text("\(media.lockedFormatsNote) · 点此登录解锁")
                            .font(.caption)
                    }
                    .foregroundStyle(palette.textTertiary)
                }
                .buttonStyle(.plain)
            }

            // Bottom action row
            HStack(spacing: 8) {
                if media.coverURL != nil && !media.isGallery {
                    Button(action: onSaveCover) {
                        Group {
                            if card.isSavingCover {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "photo.badge.arrow.down")
                                    .font(.system(size: 16, weight: .medium))
                            }
                        }
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 36, height: 36)
                        .background(palette.subtle, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(card.isSavingCover)
                    .accessibilityLabel("保存封面")
                }

                if selectedOption?.kind == .video || selectedOption?.kind == .audio {
                    Button(action: onOpenClipSheet) {
                        Image(systemName: "scissors")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(card.lastClipRange != nil ? palette.accent : palette.textSecondary)
                            .frame(width: 36, height: 36)
                            .background(card.lastClipRange != nil ? palette.tintAccent : palette.subtle, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("只下一段")
                }

                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 36, height: 36)
                        .background(palette.subtle, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除卡片")

                Spacer(minLength: 4)

                Button {
                    downloadTapCount += 1
                    onDownload()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                        Text(card.enqueuedCount > 0 ? "再次下载" : "下载")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(palette.primary, in: Capsule())
                }
                .buttonStyle(ClaudePressButtonStyle())
            }
        }
    }

    private func coverThumbnail(media: ParsedMedia) -> some View {
        Group {
            if let coverURL = media.coverURL {
                AsyncImage(url: coverURL) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        coverPlaceholder(platform: media.platform)
                    }
                }
            } else {
                coverPlaceholder(platform: media.platform)
            }
        }
        .frame(width: 112, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
        .onTapGesture {
            if media.coverURL != nil && !media.isGallery {
                onSaveCover()
            }
        }
    }

    private func coverPlaceholder(platform: String) -> some View {
        ZStack {
            palette.subtle
            Text(platform.isEmpty ? "视频" : platform)
                .font(.caption2.weight(.medium))
                .foregroundStyle(palette.textTertiary)
        }
    }

    private func galleryStrip(media: ParsedMedia, pickedImages: Set<Int>?) -> some View {
        let previewItems = Array(media.galleryImages.prefix(4))
        let remaining = max(0, media.galleryImages.count - previewItems.count)
        let label = pickedImages.map { "已选 \($0.count)/\(media.galleryImages.count) 张 · 改选" } ?? "选择图片（共 \(media.galleryImages.count) 张）"

        return Button(action: onOpenGalleryPicker) {
            HStack(spacing: 6) {
                ForEach(previewItems) { item in
                    let isPicked = pickedImages?.contains(item.index) ?? true
                    ZStack {
                        if let url = URL(string: item.thumbnailURL.isEmpty ? item.originalURL : item.thumbnailURL) {
                            AsyncImage(url: url) { phase in
                                if case .success(let img) = phase {
                                    img.resizable().scaledToFill()
                                } else {
                                    palette.subtle
                                }
                            }
                        } else {
                            palette.subtle
                        }
                        if !isPicked {
                            palette.background.opacity(0.6)
                        }
                    }
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }

                if remaining > 0 {
                    Text("+\(remaining)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 36, height: 36)
                        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }

                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.accent)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func quickFlagsBar(media: ParsedMedia) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if !media.subtitles.isEmpty || !media.isGallery {
                    flagToggleChip(
                        title: "字幕",
                        systemImage: "captions.bubble",
                        isOn: $downloadDefaults.subtitles
                    )
                }
                if media.coverURL != nil && !media.isGallery {
                    flagToggleChip(
                        title: "封面",
                        systemImage: "photo",
                        isOn: $downloadDefaults.cover
                    )
                }
                if media.hasDanmaku {
                    flagToggleChip(
                        title: "弹幕版",
                        systemImage: "text.bubble",
                        isOn: $downloadDefaults.danmaku
                    )
                }
            }
        }
    }

    private func flagToggleChip(title: String, systemImage: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : systemImage)
                    .font(.caption2)
                Text(title)
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(isOn.wrappedValue ? palette.accent : palette.textTertiary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(isOn.wrappedValue ? palette.tintAccent : palette.subtle, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Playlist State

    private func playlistContent(sheet: PlaylistSheet) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.subtle)
                    .frame(width: 112, height: 64)
                    .overlay {
                        Image(systemName: "list.bullet.rectangle.portrait")
                            .font(.title2)
                            .foregroundStyle(palette.textTertiary)
                    }

                VStack(alignment: .leading, spacing: 5) {
                    Text(sheet.title.isEmpty ? "合集 / 播放列表" : sheet.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.text)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        if !sheet.platform.isEmpty {
                            platformBadge(sheet.platform)
                        }
                        if !sheet.label.isEmpty {
                            pillBadge(sheet.label, foreground: palette.info, background: palette.info.opacity(0.14))
                        }
                    }

                    let info = [sheet.uploader, sheet.summary].filter { !$0.isEmpty }.joined(separator: " · ")
                    if !info.isEmpty {
                        Text(info)
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 36, height: 36)
                        .background(palette.subtle, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除卡片")

                Spacer()

                Button {
                    onOpenPlaylist(sheet)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "list.bullet")
                        Text("选择视频（\(sheet.entries.count)）")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(palette.primary, in: Capsule())
                }
                .buttonStyle(ClaudePressButtonStyle())
            }
        }
    }

    // MARK: - Error State

    private func errorContent(info: ParseErrorInfo) -> some View {
        let plan = ErrorCardActionPlan(
            error: info,
            allowsOnlineCoreUpdate: AppEnvironment.distribution.allowsOnlineCoreUpdate
        )

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(palette.error)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 4) {
                    Text(info.title.isEmpty ? "解析失败" : info.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.error)

                    if !info.body.isEmpty {
                        Text(info.body)
                            .font(.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(card.sourceURL)
                        .font(.caption2)
                        .foregroundStyle(palette.textQuaternary)
                        .lineLimit(1)

                    if plan.showsHelp {
                        Button("看详细步骤", action: onOpenHelp)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(palette.accent)
                            .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }

            FlowChipLayout(spacing: 8) {
                Button("移除", action: onRemove)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                if plan.showsRetry {
                    Button {
                        onRetry()
                    } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                switch plan.primaryAction {
                case .openLogin(let label, let isProminent):
                    if isProminent {
                        Button {
                            onOpenLogin()
                        } label: {
                            Label(label, systemImage: "person.crop.circle")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                        .controlSize(.small)
                    } else {
                        Button {
                            onOpenLogin()
                        } label: {
                            Label(label, systemImage: "person.crop.circle")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                case .importCookies(let label):
                    Button {
                        onOpenLogin()
                    } label: {
                        Label(label, systemImage: "doc.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.accent)
                    .controlSize(.small)
                case .none:
                    EmptyView()
                }

                if plan.showsCheckCoreUpdate {
                    Button {
                        onOpenSettings()
                    } label: {
                        Label("检查内核更新", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.brand)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Helpers

    private func platformBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(palette.subtle, in: Capsule())
    }

    private func pillBadge(_ text: String, foreground: Color, background: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func metadataLine(for media: ParsedMedia) -> String {
        let durOrGallery = media.gallerySummary.isEmpty
            ? HomeFormatting.duration(media.durationSeconds)
            : media.gallerySummary
        return [media.uploader, durOrGallery]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private func hasInfoChips(for media: ParsedMedia) -> Bool {
        !media.historyHits.isEmpty
            || !media.subtitles.isEmpty
            || media.hasDanmaku
            || media.collection != nil
            || HomeFormatting.supportsComments(platform: media.platform, url: media.sourceURL)
    }

    private func collectionChipLabel(_ collection: CollectionSummary) -> String {
        let pos: String
        if !collection.positionLabel.isEmpty {
            pos = " \(collection.positionLabel)"
        } else if collection.count > 0 && collection.currentIndex >= 0 {
            pos = " \(collection.currentIndex + 1)/\(collection.count)"
        } else if collection.count > 0 {
            pos = " \(collection.count) 个"
        } else {
            pos = ""
        }
        let kind = collection.kind.isEmpty ? "合集" : collection.kind
        return "\(kind)\(pos) · 选集"
    }
}

/// Lightweight wrapping flow layout for card badges and action buttons.
struct FlowChipLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += lineHeight + spacing
                lineHeight = 0
            }
            usedWidth = max(usedWidth, currentX + size.width)
            currentX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }

        return CGSize(width: usedWidth, height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += lineHeight + spacing
                lineHeight = 0
            }
            view.place(at: CGPoint(x: currentX, y: currentY), proposal: ProposedViewSize(size))
            currentX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
