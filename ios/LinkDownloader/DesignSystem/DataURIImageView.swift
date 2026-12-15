import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// Decodes `data:image/...;base64,...` URIs returned by the Pan / Telegram Go engine into `UIImage`
/// with an in-memory `NSCache` and off-main-thread decoding + decompression (`preparingForDisplay()`).
enum DataURIImageDecoder {
    private static let cache: NSCache<NSString, UIImage> = {
        let store = NSCache<NSString, UIImage>()
        store.countLimit = 256
        store.totalCostLimit = 32 * 1024 * 1024
        return store
    }()

    private static func cacheKey(for dataURI: String) -> NSString {
        let digest = SHA256.hash(data: Data(dataURI.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() as NSString
    }

    private static func pixelCost(of image: UIImage) -> Int {
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        return max(1, width * height * 4)
    }

    static func cachedImage(for dataURI: String) -> UIImage? {
        guard !dataURI.isEmpty else { return nil }
        return cache.object(forKey: cacheKey(for: dataURI))
    }

    /// Synchronous cached decode (retained for tests and non-UI callers).
    static func decode(_ dataURI: String) -> UIImage? {
        guard !dataURI.isEmpty else { return nil }
        let key = cacheKey(for: dataURI)
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let image = decodeRaw(dataURI) else { return nil }
        cache.setObject(image, forKey: key, cost: pixelCost(of: image))
        return image
    }

    /// Off-main-thread Base64 decode + display decompression with `NSCache` memoization.
    static func decodeAsync(_ dataURI: String) async -> UIImage? {
        guard !dataURI.isEmpty else { return nil }
        let key = cacheKey(for: dataURI)
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
            guard let raw = decodeRaw(dataURI) else { return nil }
            return raw.preparingForDisplay() ?? raw
        }.value
        if let decoded {
            cache.setObject(decoded, forKey: key, cost: pixelCost(of: decoded))
        }
        return decoded
    }

    private static func decodeRaw(_ dataURI: String) -> UIImage? {
        let base64Part: Substring
        if let commaIndex = dataURI.firstIndex(of: ",") {
            base64Part = dataURI[dataURI.index(after: commaIndex)...]
        } else {
            base64Part = dataURI[...]
        }
        guard let data = Data(base64Encoded: String(base64Part), options: .ignoreUnknownCharacters) else {
            return nil
        }
        return UIImage(data: data)
    }
}

/// Async SwiftUI view that renders a `data:image/...` URI without ever performing Base64 or image
/// decoding on the main thread during `body` evaluation.
struct DataURIImageView<Content: View, Placeholder: View>: View {
    let dataURI: String?
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var decodedImage: UIImage?
    @State private var decodedURI: String?

    init(
        dataURI: String?,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.dataURI = dataURI
        self.content = content
        self.placeholder = placeholder
    }

    var body: some View {
        Group {
            if let decodedImage, decodedURI == dataURI {
                content(Image(uiImage: decodedImage))
            } else {
                placeholder()
            }
        }
        .task(id: dataURI) {
            guard let uri = dataURI, !uri.isEmpty else {
                decodedImage = nil
                decodedURI = nil
                return
            }
            if let cached = DataURIImageDecoder.cachedImage(for: uri) {
                decodedImage = cached
                decodedURI = uri
                return
            }
            let image = await DataURIImageDecoder.decodeAsync(uri)
            guard !Task.isCancelled else { return }
            decodedImage = image
            decodedURI = uri
        }
    }
}
