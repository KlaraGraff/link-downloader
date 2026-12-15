import SwiftUI
#if canImport(Nuke) && canImport(NukeUI)
import Nuke
import NukeUI
#endif

/// Dedicated Nuke pipeline for cover thumbnails: downsamples off the main thread and stores
/// compressed entries in `Caches/` (PLAN.md §6 / §9 / §11).
enum CoverImagePipeline {
    #if canImport(Nuke)
    static let shared: ImagePipeline = {
        var config = ImagePipeline.Configuration.withDataCache(
            name: "io.github.klaragraff.linkdownloader.covers",
            sizeLimit: 128 * 1024 * 1024
        )
        config.isProgressiveDecodingEnabled = false
        config.isStoringPreviewsInMemoryCache = false
        config.dataLoadingQueue.maxConcurrentTaskCount = 4
        config.imageDecodingQueue.maxConcurrentTaskCount = 2
        return ImagePipeline(configuration: config)
    }()

    static let prefetcher = ImagePrefetcher(pipeline: shared)

    static func makeRequest(
        url: URL,
        targetSize: CGSize,
        contentMode: ImageProcessingOptions.ContentMode = .aspectFill
    ) -> ImageRequest {
        let clampedSize = CGSize(
            width: max(16, targetSize.width),
            height: max(16, targetSize.height)
        )
        return ImageRequest(
            url: url,
            processors: [
                ImageProcessors.Resize(
                    size: clampedSize,
                    unit: .points,
                    contentMode: contentMode
                )
            ]
        )
    }

    static func startPrefetching(urls: [URL], targetSize: CGSize) {
        let requests = urls.map { makeRequest(url: $0, targetSize: targetSize) }
        prefetcher.startPrefetching(with: requests)
    }

    static func stopPrefetching(urls: [URL], targetSize: CGSize) {
        let requests = urls.map { makeRequest(url: $0, targetSize: targetSize) }
        prefetcher.stopPrefetching(with: requests)
    }
    #else
    static func startPrefetching(urls: [URL], targetSize: CGSize) {}
    static func stopPrefetching(urls: [URL], targetSize: CGSize) {}
    #endif
}

/// Downsampled, disk-cached cover image view backed by Nuke 14.0.0 (`NukeUI.LazyImage`).
/// Decodes images off the main thread at the exact display size so lists scroll smoothly at 60/120 fps.
struct CoverImageView: View {
    let url: URL?
    let size: CGSize
    var cornerRadius: CGFloat = 10
    var contentMode: ContentMode = .fill
    var placeholderSymbol: String = "film"
    var placeholderText: String? = nil
    var fillContainer: Bool = false
    var showsBorder: Bool = true

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        url: URL?,
        size: CGSize = CGSize(width: 120, height: 68),
        cornerRadius: CGFloat = 10,
        contentMode: ContentMode = .fill,
        placeholderSymbol: String = "film",
        placeholderText: String? = nil,
        fillContainer: Bool = false,
        showsBorder: Bool = true
    ) {
        self.url = url
        self.size = size
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.placeholderSymbol = placeholderSymbol
        self.placeholderText = placeholderText
        self.fillContainer = fillContainer
        self.showsBorder = showsBorder
    }

    var body: some View {
        Group {
            if let url {
                #if canImport(Nuke) && canImport(NukeUI)
                let resizeMode: ImageProcessingOptions.ContentMode = contentMode == .fit ? .aspectFit : .aspectFill
                let request = CoverImagePipeline.makeRequest(
                    url: url,
                    targetSize: size,
                    contentMode: resizeMode
                )
                LazyImage(request: request) { state in
                    if let image = state.image {
                        image
                            .resizable()
                            .aspectRatio(contentMode: contentMode)
                            .transition(reduceMotion ? .identity : .opacity)
                    } else if state.error != nil {
                        placeholderView(symbol: "photo")
                    } else {
                        placeholderView(symbol: placeholderSymbol)
                    }
                }
                .pipeline(CoverImagePipeline.shared)
                #else
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: contentMode)
                    case .failure:
                        placeholderView(symbol: "photo")
                    case .empty:
                        placeholderView(symbol: placeholderSymbol)
                    @unknown default:
                        placeholderView(symbol: placeholderSymbol)
                    }
                }
                #endif
            } else {
                placeholderView(symbol: placeholderSymbol)
            }
        }
        .frame(
            width: fillContainer ? nil : size.width,
            height: fillContainer ? nil : size.height
        )
        .frame(
            maxWidth: fillContainer ? .infinity : nil,
            maxHeight: fillContainer ? .infinity : nil
        )
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            if showsBorder {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(palette.border.opacity(0.6), lineWidth: 0.5)
            }
        }
    }

    private func placeholderView(symbol: String) -> some View {
        ZStack {
            palette.subtle
            if let placeholderText, !placeholderText.isEmpty {
                Text(placeholderText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.textTertiary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: min(size.width, size.height) * 0.28, weight: .regular))
                    .foregroundStyle(palette.textQuaternary)
            }
        }
    }
}

#Preview {
    VStack(spacing: 16) {
        CoverImageView(url: nil, size: CGSize(width: 160, height: 90))
        CoverImageView(url: URL(string: "https://example.com/cover.jpg"), size: CGSize(width: 160, height: 90))
    }
    .padding()
}
