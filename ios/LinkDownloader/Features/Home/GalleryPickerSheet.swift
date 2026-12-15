import CoreKit
import SwiftUI

/// Native `LazyVGrid` multi-select gallery picker with Live Photo save-mode switcher (PLAN.md §10 / WO-05).
struct GalleryPickerSheet: View {
    let media: ParsedMedia
    let initialPicked: Set<Int>?
    let initialSelectedOptionIndex: Int
    let onApplyAndDownload: (Set<Int>?, Int) -> Void
    let onSaveSelectionOnly: (Set<Int>?, Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var chosenIndices: Set<Int>
    @State private var selectedSaveOptionIndex: Int
    @State private var previewImage: GalleryImageItem?
    @State private var tapFeedbackCount: Int = 0

    private static let cellTargetSize = CGSize(width: 140, height: 140)

    private let gridColumns = [
        GridItem(.adaptive(minimum: 100), spacing: 8)
    ]

    private var galleryThumbnailURLs: [URL] {
        media.galleryImages.compactMap { item in
            URL(string: item.thumbnailURL.isEmpty ? item.originalURL : item.thumbnailURL)
        }
    }

    init(
        media: ParsedMedia,
        initialPicked: Set<Int>?,
        initialSelectedOptionIndex: Int,
        onApplyAndDownload: @escaping (Set<Int>?, Int) -> Void,
        onSaveSelectionOnly: @escaping (Set<Int>?, Int) -> Void
    ) {
        self.media = media
        self.initialPicked = initialPicked
        self.initialSelectedOptionIndex = initialSelectedOptionIndex
        self.onApplyAndDownload = onApplyAndDownload
        self.onSaveSelectionOnly = onSaveSelectionOnly

        let allIndices = Set(media.galleryImages.map(\.index))
        _chosenIndices = State(initialValue: initialPicked ?? allIndices)

        let saveOptions = media.options.enumerated().filter { !$0.element.gallerySaveLabel.isEmpty }
        if saveOptions.contains(where: { $0.offset == initialSelectedOptionIndex }) {
            _selectedSaveOptionIndex = State(initialValue: initialSelectedOptionIndex)
        } else if let firstSave = saveOptions.first?.offset {
            _selectedSaveOptionIndex = State(initialValue: firstSave)
        } else {
            _selectedSaveOptionIndex = State(initialValue: initialSelectedOptionIndex)
        }
    }

    private var saveModeOptions: [(offset: Int, option: MediaOption)] {
        media.options.enumerated()
            .filter { !$0.element.gallerySaveLabel.isEmpty }
            .map { (offset: $0.offset, option: $0.element) }
    }

    private var selectedLiveCount: Int {
        media.galleryImages.filter { $0.isLivePhoto && chosenIndices.contains($0.index) }.count
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                selectionToolbar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)

                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(media.galleryImages) { item in
                            galleryCell(item)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 16)
                }

                bottomBar
            }
            .background(palette.background.ignoresSafeArea())
            .sensoryFeedback(Motion.Feedback.buttonTap, trigger: tapFeedbackCount)
            .navigationTitle("选择图片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("仅保存勾选") {
                        onSaveSelectionOnly(normalizedSelection(), selectedSaveOptionIndex)
                        dismiss()
                    }
                    .disabled(chosenIndices.isEmpty)
                }
            }
            .sheet(item: $previewImage) { item in
                GalleryImagePreviewSheet(
                    images: media.galleryImages,
                    currentItem: item,
                    chosenIndices: $chosenIndices
                )
            }
            .onAppear {
                CoverImagePipeline.startPrefetching(urls: galleryThumbnailURLs, targetSize: Self.cellTargetSize)
            }
            .onDisappear {
                CoverImagePipeline.stopPrefetching(urls: galleryThumbnailURLs, targetSize: Self.cellTargetSize)
            }
        }
    }

    private var selectionToolbar: some View {
        HStack(spacing: 8) {
            actionChip("全选") {
                chosenIndices = Set(media.galleryImages.map(\.index))
                tapFeedbackCount += 1
            }
            actionChip("全不选") {
                chosenIndices.removeAll()
                tapFeedbackCount += 1
            }
            actionChip("反选") {
                let all = Set(media.galleryImages.map(\.index))
                chosenIndices = all.subtracting(chosenIndices)
                tapFeedbackCount += 1
            }

            Spacer(minLength: 4)

            Text(statusSummaryText)
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(palette.textSecondary)
                .contentTransition(.numericText())
                .animation(
                    Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                    value: statusSummaryText
                )
        }
    }

    private var statusSummaryText: String {
        let base = "已选 \(chosenIndices.count)/\(media.galleryImages.count)"
        return selectedLiveCount > 0 ? "\(base) · \(selectedLiveCount) 实况" : base
    }

    private func galleryCell(_ item: GalleryImageItem) -> some View {
        let isSelected = chosenIndices.contains(item.index)

        let thumbURL = URL(string: item.thumbnailURL.isEmpty ? item.originalURL : item.thumbnailURL)

        return ZStack {
            Rectangle()
                .fill(palette.subtle)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    CoverImageView(
                        url: thumbURL,
                        size: Self.cellTargetSize,
                        cornerRadius: 0,
                        contentMode: .fill,
                        placeholderSymbol: "photo",
                        fillContainer: true,
                        showsBorder: false
                    )
                }
                .clipped()

            if !isSelected {
                palette.background.opacity(0.55)
            }

            // Badges and selection ring
            VStack {
                HStack {
                    if item.isLivePhoto {
                        badge("实况")
                    }
                    Spacer()
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(isSelected ? palette.accent : .white)
                        .background(
                            Circle()
                                .fill(isSelected ? .white : .black.opacity(0.35))
                                .padding(2)
                        )
                }
                Spacer()
                HStack {
                    badge(String(format: "%02d", item.index))
                    Spacer()
                }
            }
            .padding(6)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(isSelected ? palette.accent : palette.border, lineWidth: isSelected ? 2.5 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            toggle(item.index)
        }
        .contextMenu {
            Button {
                previewImage = item
            } label: {
                Label("查看大图", systemImage: "magnifyingglass")
            }

            Button {
                toggle(item.index)
            } label: {
                Label(isSelected ? "取消勾选" : "勾选这张", systemImage: isSelected ? "minus.circle" : "checkmark.circle")
            }
        }
    }

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider().overlay(palette.border)

            if saveModeOptions.count > 1 {
                HStack(spacing: 10) {
                    Text("实况存法")
                        .font(.subheadline)
                        .foregroundStyle(palette.textSecondary)

                    Picker("实况存法", selection: $selectedSaveOptionIndex) {
                        ForEach(saveModeOptions, id: \.offset) { offset, option in
                            Text(option.gallerySaveLabel).tag(offset)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Text("iOS 支持将实况配对直接写入系统相册「实况照片」，也可选择分别存图与视频。")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
            }

            Text("轻点勾选图片，长按查看大图。仅下载勾选的图片并保留原序号。")
                .font(.caption)
                .foregroundStyle(palette.textTertiary)

            Button {
                guard !chosenIndices.isEmpty else { return }
                onApplyAndDownload(normalizedSelection(), selectedSaveOptionIndex)
                dismiss()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                    Text(chosenIndices.isEmpty ? "先勾选图片" : "下载选中的 \(chosenIndices.count) 张")
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(
                            Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                            value: chosenIndices.count
                        )
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(chosenIndices.isEmpty ? palette.textTertiary : palette.onAccent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    chosenIndices.isEmpty ? palette.subtle : palette.accent,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
            }
            .buttonStyle(ClaudePressButtonStyle())
            .disabled(chosenIndices.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .padding(.top, 6)
        .background(palette.surface)
    }

    private func toggle(_ index: Int) {
        if chosenIndices.contains(index) {
            chosenIndices.remove(index)
        } else {
            chosenIndices.insert(index)
        }
        tapFeedbackCount += 1
    }

    private func normalizedSelection() -> Set<Int>? {
        chosenIndices.count == media.galleryImages.count ? nil : chosenIndices
    }

    private func actionChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.caption.weight(.medium))
            .foregroundStyle(palette.text)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(palette.surface, in: Capsule())
            .overlay(Capsule().stroke(palette.borderStrong, lineWidth: 1))
            .buttonStyle(.plain)
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

private struct GalleryImagePreviewSheet: View {
    let images: [GalleryImageItem]
    @State var currentItem: GalleryImageItem
    @Binding var chosenIndices: Set<Int>

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette

    private var currentPosition: Int {
        images.firstIndex(where: { $0.index == currentItem.index }) ?? 0
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                GeometryReader { proxy in
                    let previewURL = URL(string: currentItem.originalURL.isEmpty ? currentItem.thumbnailURL : currentItem.originalURL)
                    let targetSize = CGSize(
                        width: max(200, proxy.size.width),
                        height: max(200, proxy.size.height)
                    )
                    CoverImageView(
                        url: previewURL,
                        size: targetSize,
                        cornerRadius: 0,
                        contentMode: .fit,
                        placeholderSymbol: "photo",
                        fillContainer: true,
                        showsBorder: false
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                HStack(spacing: 12) {
                    Button("上一张") {
                        if currentPosition > 0 {
                            currentItem = images[currentPosition - 1]
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(currentPosition <= 0)

                    Button("下一张") {
                        if currentPosition < images.count - 1 {
                            currentItem = images[currentPosition + 1]
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(currentPosition >= images.count - 1)

                    Spacer()

                    let isSelected = chosenIndices.contains(currentItem.index)
                    Button(isSelected ? "取消勾选" : "勾选这张") {
                        if isSelected {
                            chosenIndices.remove(currentItem.index)
                        } else {
                            chosenIndices.insert(currentItem.index)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isSelected ? palette.textSecondary : palette.accent)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("第 \(currentItem.index) / \(images.count) 张" + (currentItem.isLivePhoto ? " · 实况" : ""))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
