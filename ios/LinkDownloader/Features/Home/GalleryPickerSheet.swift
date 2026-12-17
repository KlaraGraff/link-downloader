import CoreKit
#if canImport(Nuke)
import Nuke
#endif
import SwiftUI
import UIKit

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
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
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
            .fullScreenCover(item: $previewImage) { item in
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
        .animation(Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion), value: isSelected)
        .contentShape(Rectangle())
        .onTapGesture {
            toggle(item.index)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(item.index) 张\(item.isLivePhoto ? "，实况照片" : "")")
        .accessibilityValue(isSelected ? "已勾选" : "未勾选")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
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
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 14))
            .controlSize(.large)
            .tint(palette.accent)
            .disabled(chosenIndices.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .padding(.top, 10)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider().overlay(palette.border)
        }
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
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(palette.textSecondary)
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

struct GalleryImagePreviewSheet: View {
    let images: [GalleryImageItem]
    @Binding var chosenIndices: Set<Int>

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var selectedItemIndex: Int
    @State private var selectionFeedbackCount: Int = 0

    init(
        images: [GalleryImageItem],
        currentItem: GalleryImageItem,
        chosenIndices: Binding<Set<Int>>
    ) {
        self.images = images
        self._chosenIndices = chosenIndices
        self._selectedItemIndex = State(initialValue: currentItem.index)
    }

    private var currentItem: GalleryImageItem {
        images.first(where: { $0.index == selectedItemIndex })
            ?? images.first
            ?? GalleryImageItem(index: 1, thumbnailURL: "", isLivePhoto: false, originalURL: "")
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $selectedItemIndex) {
                ForEach(images) { item in
                    ZoomableGalleryPageView(
                        item: item,
                        isCurrentPage: selectedItemIndex == item.index
                    )
                    .clipped()
                    .tag(item.index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .automatic))
            .background(Color.black.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack(spacing: 12) {
                    Text("左右滑动翻页 · 双指缩放")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))

                    Spacer()

                    let isSelected = chosenIndices.contains(currentItem.index)
                    Button {
                        selectionFeedbackCount += 1
                        if isSelected {
                            chosenIndices.remove(currentItem.index)
                        } else {
                            chosenIndices.insert(currentItem.index)
                        }
                    } label: {
                        Label(
                            isSelected ? "取消勾选" : "勾选这张",
                            systemImage: isSelected ? "checkmark.circle.fill" : "circle"
                        )
                        .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(isSelected ? palette.textSecondary : palette.accent)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
            .navigationTitle("第 \(currentItem.index) / \(images.count) 张" + (currentItem.isLivePhoto ? " · 实况" : ""))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sensoryFeedback(Motion.Feedback.selection, trigger: selectionFeedbackCount)
            .onChange(of: selectedItemIndex) { _, newIndex in
                prefetchNeighbors(around: newIndex)
            }
            .onAppear {
                prefetchNeighbors(around: selectedItemIndex)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func prefetchNeighbors(around itemIndex: Int) {
        guard let pos = images.firstIndex(where: { $0.index == itemIndex }) else { return }
        let neighborIndices = [pos - 1, pos + 1].filter { images.indices.contains($0) }
        let urls = neighborIndices.compactMap { idx -> URL? in
            let item = images[idx]
            return URL(string: item.originalURL.isEmpty ? item.thumbnailURL : item.originalURL)
        }
        guard !urls.isEmpty else { return }
        CoverImagePipeline.startPrefetching(urls: urls, targetSize: CGSize(width: 430, height: 760))
    }
}

// MARK: - Photos-style UIScrollView Zoom Container (N10 / D4=A)

enum GalleryZoomPolicy {
    static let minimumScale: CGFloat = 1.0
    static let maximumScale: CGFloat = 4.0
    static let doubleTapZoomScale: CGFloat = 2.5
    static let zoomedThreshold: CGFloat = 1.01
    static let snapToMinimumThreshold: CGFloat = 1.05
    static let maxDecodedDimensionPoints: CGFloat = 1600

    static func clampedScale(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite else { return minimumScale }
        return min(max(scale, minimumScale), maximumScale)
    }

    static func settledScale(afterZooming scale: CGFloat) -> CGFloat {
        let clamped = clampedScale(scale)
        return clamped < snapToMinimumThreshold ? minimumScale : clamped
    }

    static func isZoomed(_ scale: CGFloat) -> Bool {
        scale > zoomedThreshold
    }

    static func aspectFitSize(for contentSize: CGSize, in containerSize: CGSize) -> CGSize {
        guard containerSize.width > 0, containerSize.height > 0 else { return .zero }
        guard contentSize.width > 0, contentSize.height > 0 else { return containerSize }
        let ratio = min(containerSize.width / contentSize.width, containerSize.height / contentSize.height)
        return CGSize(
            width: max(1, floor(contentSize.width * ratio)),
            height: max(1, floor(contentSize.height * ratio))
        )
    }

    static func centeredInsets(contentSize: CGSize, containerSize: CGSize) -> UIEdgeInsets {
        let horizontal = max(0, (containerSize.width - contentSize.width) * 0.5)
        let vertical = max(0, (containerSize.height - contentSize.height) * 0.5)
        return UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }

    static func zoomRect(
        forScale scale: CGFloat,
        center: CGPoint,
        in containerSize: CGSize,
        contentBounds: CGRect
    ) -> CGRect {
        let clamped = clampedScale(scale)
        guard clamped > 0, containerSize.width > 0, containerSize.height > 0 else {
            return contentBounds
        }
        let width = containerSize.width / clamped
        let height = containerSize.height / clamped
        let clampedX = min(max(center.x, contentBounds.minX), contentBounds.maxX)
        let clampedY = min(max(center.y, contentBounds.minY), contentBounds.maxY)
        return CGRect(
            x: clampedX - width * 0.5,
            y: clampedY - height * 0.5,
            width: width,
            height: height
        )
    }
}

@MainActor
final class GalleryZoomScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()
    let doubleTapGesture = UITapGestureRecognizer()

    var reduceMotion: Bool = false

    private let placeholderView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 36, weight: .regular)
        let view = UIImageView(image: UIImage(systemName: "photo", withConfiguration: config))
        view.tintColor = UIColor.white.withAlphaComponent(0.45)
        view.contentMode = .center
        view.isHidden = true
        return view
    }()

    private let activityIndicator: UIActivityIndicatorView = {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = .white
        spinner.hidesWhenStopped = true
        return spinner
    }()

    private var lastLayoutBoundsSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = GalleryZoomPolicy.minimumScale
        maximumZoomScale = GalleryZoomPolicy.maximumScale
        clipsToBounds = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        bouncesZoom = true
        backgroundColor = .clear

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.isUserInteractionEnabled = false
        addSubview(imageView)
        addSubview(placeholderView)
        addSubview(activityIndicator)

        doubleTapGesture.numberOfTapsRequired = 2
        doubleTapGesture.addTarget(self, action: #selector(onDoubleTap(_:)))
        addGestureRecognizer(doubleTapGesture)

        updatePanInteractionForCurrentZoom()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let viewportCenter = CGPoint(x: bounds.width * 0.5, y: bounds.height * 0.5)
        placeholderView.bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        placeholderView.center = viewportCenter
        activityIndicator.center = viewportCenter

        guard bounds.width > 0, bounds.height > 0 else { return }
        if bounds.size != lastLayoutBoundsSize {
            lastLayoutBoundsSize = bounds.size
            reconfigureContentGeometry(resetZoom: !GalleryZoomPolicy.isZoomed(zoomScale))
        }
    }

    func showLoading() {
        imageView.image = nil
        placeholderView.isHidden = true
        activityIndicator.startAnimating()
        resetZoom(animated: false)
    }

    func setImage(_ image: UIImage?) {
        activityIndicator.stopAnimating()
        imageView.image = image
        placeholderView.isHidden = (image != nil)
        reconfigureContentGeometry(resetZoom: true)
    }

    func applyZoomScale(_ scale: CGFloat, animated: Bool) {
        let clamped = GalleryZoomPolicy.clampedScale(scale)
        setZoomScale(clamped, animated: animated)
        centerContent()
        updatePanInteractionForCurrentZoom()
    }

    func resetZoom(animated: Bool) {
        let shouldAnimate = animated && !reduceMotion
        if zoomScale != minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: shouldAnimate)
        }
        centerContent()
        if !shouldAnimate {
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        }
        updatePanInteractionForCurrentZoom()
    }

    func handleDoubleTap(at locationInImageView: CGPoint, animated: Bool? = nil) {
        guard imageView.image != nil else { return }
        let shouldAnimate = (animated ?? true) && !reduceMotion
        if GalleryZoomPolicy.isZoomed(zoomScale) {
            resetZoom(animated: shouldAnimate)
            return
        }
        let targetRect = GalleryZoomPolicy.zoomRect(
            forScale: GalleryZoomPolicy.doubleTapZoomScale,
            center: locationInImageView,
            in: bounds.size,
            contentBounds: imageView.bounds
        )
        panGestureRecognizer.isEnabled = true
        bounces = true
        alwaysBounceHorizontal = true
        alwaysBounceVertical = true
        zoom(to: targetRect, animated: shouldAnimate)
        centerContent()
        updatePanInteractionForCurrentZoom()
    }

    @objc private func onDoubleTap(_ recognizer: UITapGestureRecognizer) {
        let location = recognizer.location(in: imageView)
        handleDoubleTap(at: location)
    }

    private func reconfigureContentGeometry(resetZoom: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let previousScale = zoomScale
        if zoomScale != minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: false)
        }
        let baseSize = GalleryZoomPolicy.aspectFitSize(
            for: imageView.image?.size ?? .zero,
            in: bounds.size
        )
        imageView.transform = .identity
        imageView.frame = CGRect(origin: .zero, size: baseSize)
        contentSize = baseSize

        if !resetZoom && GalleryZoomPolicy.isZoomed(previousScale) {
            setZoomScale(GalleryZoomPolicy.clampedScale(previousScale), animated: false)
        }
        centerContent()
        if resetZoom || !GalleryZoomPolicy.isZoomed(zoomScale) {
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        }
        updatePanInteractionForCurrentZoom()
    }

    private func centerContent() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        contentInset = GalleryZoomPolicy.centeredInsets(
            contentSize: imageView.frame.size,
            containerSize: bounds.size
        )
    }

    private func updatePanInteractionForCurrentZoom() {
        let zoomed = GalleryZoomPolicy.isZoomed(zoomScale)
        panGestureRecognizer.isEnabled = zoomed
        bounces = zoomed
        alwaysBounceHorizontal = zoomed
        alwaysBounceVertical = zoomed
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView.image != nil ? imageView : nil
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        panGestureRecognizer.isEnabled = true
        bounces = true
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        updatePanInteractionForCurrentZoom()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        let settled = GalleryZoomPolicy.settledScale(afterZooming: scale)
        if settled == minimumZoomScale && abs(zoomScale - minimumZoomScale) > 0.001 {
            resetZoom(animated: true)
        } else {
            centerContent()
            updatePanInteractionForCurrentZoom()
        }
    }
}

struct ZoomableGalleryPageView: UIViewRepresentable {
    let item: GalleryImageItem
    let isCurrentPage: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var previewURL: URL? {
        URL(string: item.originalURL.isEmpty ? item.thumbnailURL : item.originalURL)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> GalleryZoomScrollView {
        let scrollView = GalleryZoomScrollView(frame: .zero)
        scrollView.reduceMotion = reduceMotion
        scrollView.accessibilityIdentifier = "galleryZoomPage_\(item.index)"
        scrollView.accessibilityLabel = "第 \(item.index) 张大图\(item.isLivePhoto ? "，实况照片" : "")"
        context.coordinator.wasCurrentPage = isCurrentPage
        context.coordinator.loadIfNeeded(url: previewURL, into: scrollView)
        return scrollView
    }

    func updateUIView(_ scrollView: GalleryZoomScrollView, context: Context) {
        scrollView.reduceMotion = reduceMotion
        scrollView.accessibilityIdentifier = "galleryZoomPage_\(item.index)"
        scrollView.accessibilityLabel = "第 \(item.index) 张大图\(item.isLivePhoto ? "，实况照片" : "")"

        if context.coordinator.wasCurrentPage && !isCurrentPage {
            scrollView.resetZoom(animated: false)
        }
        context.coordinator.wasCurrentPage = isCurrentPage
        context.coordinator.loadIfNeeded(url: previewURL, into: scrollView)
    }

    static func dismantleUIView(_ scrollView: GalleryZoomScrollView, coordinator: Coordinator) {
        coordinator.cancelLoad()
        scrollView.resetZoom(animated: false)
    }

    @MainActor
    final class Coordinator {
        var wasCurrentPage: Bool = false
        private var loadedURL: URL?
        private var loadTask: Task<Void, Never>?

        func cancelLoad() {
            loadTask?.cancel()
            loadTask = nil
        }

        func loadIfNeeded(url: URL?, into scrollView: GalleryZoomScrollView) {
            if url == loadedURL, (scrollView.imageView.image != nil || loadTask != nil) {
                return
            }
            cancelLoad()
            loadedURL = url

            guard let url else {
                scrollView.setImage(nil)
                return
            }

            scrollView.showLoading()
            loadTask = Task { [weak self, weak scrollView] in
                let loadedImage = await Self.fetchImage(from: url)
                guard !Task.isCancelled, let scrollView, let self, self.loadedURL == url else { return }
                scrollView.setImage(loadedImage)
                self.loadTask = nil
            }
        }

        private static func fetchImage(from url: URL) async -> UIImage? {
            if url.isFileURL {
                return await Task.detached(priority: .userInitiated) {
                    UIImage(contentsOfFile: url.path)
                }.value
            }
            #if canImport(Nuke)
            let maxDim = GalleryZoomPolicy.maxDecodedDimensionPoints
            let request = CoverImagePipeline.makeRequest(
                url: url,
                targetSize: CGSize(width: maxDim, height: maxDim),
                contentMode: .aspectFit
            )
            return try? await CoverImagePipeline.shared.image(for: request)
            #else
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
            return UIImage(data: data)
            #endif
        }
    }
}
