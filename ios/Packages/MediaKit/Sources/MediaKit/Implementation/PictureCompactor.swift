import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writes the smaller copy of a downloaded picture: at most 1600 points long, as a JPEG (ImageIO cannot write WebP).
/// Like the Android app, it leaves alone what a plain copy would damage: animations, attached clips, HDR, wide
/// colour, more than 8 bits, and see-through pictures. The caller then keeps the original.
public enum PictureCompactor {
    static let longestEdge = 1600
    static let quality = 0.82
    private static let maxPixels = 64_000_000
    private static let maxBytes = 64 << 20

    private static let oneAtATime = NSLock()

    /// One picture at a time: a large one can need 256 MB of memory.
    public static func encode(_ source: URL, to target: URL) -> Bool {
        oneAtATime.lock()
        defer { oneAtATime.unlock() }
        return autoreleasepool {
            guard isPlainFile(source),
                  let input = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetType(input) as String? != UTType.gif.identifier,
                  CGImageSourceGetCount(input) == 1,
                  let info = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
                  (1...32_768).contains(width), (1...32_768).contains(height), width * height <= maxPixels,
                  (info[kCGImagePropertyDepth] as? Int ?? 8) <= 8,
                  !hasGainMap(input) else { return false }
            // Decodes straight to the small size and applies the camera's rotation.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: min(longestEdge, max(width, height)),
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let picture = CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary),
                  picture.colorSpace?.isWideGamutRGB != true,
                  info[kCGImagePropertyHasAlpha] as? Bool != true || isOpaque(picture),
                  let output = CGImageDestinationCreateWithURL(target as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { return false }
            CGImageDestinationAddImage(output, picture, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            return CGImageDestinationFinalize(output)
        }
    }

    private static func hasGainMap(_ input: CGImageSource) -> Bool {
        var kinds = [kCGImageAuxiliaryDataTypeHDRGainMap]
        if #available(iOS 18.0, macOS 15.0, *) { kinds.append(kCGImageAuxiliaryDataTypeISOGainMap) }
        return kinds.contains { CGImageSourceCopyAuxiliaryDataInfoAtIndex(input, 0, $0) != nil }
    }

    /// Many screenshots carry an alpha channel without using it.
    private static func isOpaque(_ picture: CGImage) -> Bool {
        let width = picture.width, height = picture.height
        var alpha = [UInt8](repeating: 0, count: width * height)
        return alpha.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
            context.setBlendMode(.copy)
            context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
            return buffer.allSatisfy { $0 == 255 }
        }
    }

    /// A phone can append a clip to a JPEG, or put one in its own box of a HEIC. ImageIO shows only the still picture.
    static func isPlainFile(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        func bytes(_ count: Int, at offset: UInt64) -> Data {
            guard (try? file.seek(toOffset: offset)) != nil else { return Data() }
            return (try? file.read(upToCount: count)) ?? Data()
        }
        guard let size = try? file.seekToEnd(), size >= 12, size <= UInt64(maxBytes) else { return false }
        let head = bytes(12, at: 0)
        if head.starts(with: [0xff, 0xd8, 0xff]) { return bytes(2, at: size - 2) == Data([0xff, 0xd9]) }
        guard head[4..<8] == Data("ftyp".utf8) else { return true }
        var offset: UInt64 = 0
        for _ in 0..<1024 {
            let box = bytes(16, at: offset)
            guard box.count >= 8, !["mpvd", "moov"].contains(String(decoding: box[4..<8], as: UTF8.self)) else { return false }
            var length = box.prefix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if length == 1 {
                guard box.count == 16 else { return false }
                length = box.suffix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            }
            if length == 0 || length == size - offset { return true }
            guard length >= 8, length < size - offset else { return false }
            offset += length
        }
        return false
    }
}
