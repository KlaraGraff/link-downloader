import CoreKit
import SwiftUI

/// What to save of a post with Live Photos. Upstream's option names list the parts: 「图片 + 视频」, 「动态照片」.
enum GalleryPart: String, CaseIterable, Identifiable {
    case image = "图片"
    case video = "视频"
    case motion = "动态照片"

    var id: Self { self }
    /// The Photos app's own name for it.
    var title: String { self == .motion ? "实况照片" : rawValue }
}

extension MediaOption {
    var galleryParts: Set<GalleryPart> {
        kind == .gallery ? Set(GalleryPart.allCases.filter { gallerySaveLabel.contains($0.rawValue) }) : []
    }
}

extension ParsedMedia {
    /// The rows of the format list. A post with Live Photos has up to 13 picture options, one per combination:
    /// they share one row, and the picture page picks the combination.
    func formatRows(selected: Int) -> [Int] {
        guard galleryImages.contains(where: \.isLivePhoto) else { return Array(options.indices) }
        let pictures = options.indices.filter { options[$0].kind == .gallery }
        let shown = pictures.contains(selected) ? selected : pictures.first
        return options.indices.filter { options[$0].kind != .gallery || $0 == shown }
    }
}

/// The choice in the picture page. Same rules as Android's `galleryMode` and `galleryChoice`.
struct GallerySaveChoice: Equatable {
    var parts: Set<GalleryPart>
    var isCompressed: Bool

    /// Starts from the card's option, or from the first picture option when the card has sound or a video selected.
    init(options: [MediaOption], selected: Int) {
        let current = options.indices.contains(selected) && options[selected].kind == .gallery ? options[selected] : nil
        let start = current ?? options.first { $0.kind == .gallery && !$0.isCompressed } ?? options.first { $0.kind == .gallery }
        parts = start?.galleryParts ?? []
        isCompressed = start?.isCompressed ?? false
    }

    var isVideoOnly: Bool { parts == [.video] }

    /// The option with exactly these parts. nil when nothing is ticked. A clip has no smaller copy.
    func optionIndex(in options: [MediaOption]) -> Int? {
        guard !parts.isEmpty else { return nil }
        return options.firstIndex {
            $0.kind == .gallery && $0.galleryParts == parts && $0.isCompressed == (isCompressed && !isVideoOnly)
        }
    }

    func buttonTitle(pictures: Int, clips: Int, isAvailable: Bool) -> String {
        if pictures == 0 { return "先勾选图片" }
        if !isAvailable { return "选择保存方式" }
        if isVideoOnly { return clips == 0 ? "所选图片没有实况视频" : "下载 \(clips) 段实况视频" }
        return "下载选中的 \(pictures) 张"
    }

    func canDownload(pictures: Int, clips: Int, isAvailable: Bool) -> Bool {
        pictures > 0 && isAvailable && !(isVideoOnly && clips == 0)
    }

    func note(pictures: Int, clips: Int) -> String {
        if isVideoOnly {
            return clips > 0 ? "只保存 \(clips) 段实况视频，跳过静图和配乐。" : "勾选带「实况」标记的图片。"
        }
        var notes: [String] = []
        if parts.contains(.motion) {
            if clips > 0 { notes.append("实况照片可在系统相册里长按播放。") }
            if pictures > clips { notes.append("没有实况的 \(pictures - clips) 张只保存图片。") }
        }
        if isCompressed { notes.append("没有压缩版时在本机压缩；原图更小或不适合压缩时保留原图。") }
        return notes.joined()
    }
}

/// Parts and picture quality, for the picture page.
struct GallerySaveControls: View {
    let options: [MediaOption]
    let hasLivePhotos: Bool
    @Binding var choice: GallerySaveChoice

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if hasLivePhotos {
                // Large text sizes stack the buttons.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { partButtons }
                    VStack(alignment: .leading, spacing: 8) { partButtons }
                }
            }
            if !choice.isVideoOnly, options.contains(where: { $0.kind == .gallery && $0.isCompressed }) {
                Picker("图片质量", selection: $choice.isCompressed) {
                    Text("原图").tag(false)
                    Text("压缩图").tag(true)
                }
                .pickerStyle(.segmented)
            }
        }
    }

    @ViewBuilder
    private var partButtons: some View {
        Text("存成")
            .font(.subheadline)
            .foregroundStyle(palette.textSecondary)
            .fixedSize()
        ForEach(GalleryPart.allCases) { part in
            Toggle(isOn: Binding(
                get: { choice.parts.contains(part) },
                set: { if $0 { choice.parts.insert(part) } else { choice.parts.remove(part) } }
            )) {
                Label(part.title, systemImage: choice.parts.contains(part) ? "checkmark.circle.fill" : "circle")
                    .font(.subheadline)
                    .fixedSize()
            }
            .toggleStyle(.button)
            .buttonBorderShape(.capsule)
            .tint(palette.accent)
        }
    }
}
