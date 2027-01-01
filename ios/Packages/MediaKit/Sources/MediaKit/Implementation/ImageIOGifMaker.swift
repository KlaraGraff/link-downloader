@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Native ImageIO animated GIF encoder following the desktop `app/gif.py` compression algorithm:
/// 1. Reduce color complexity (256 → 128)
/// 2. Reduce frame rate (capped at 25 fps, down to 10 fps)
/// 3. Downscale dimensions (down to 100 px short side) until `<= maxBytes` (default 1 MB).
public struct ImageIOGifMaker: GifMaker, Sendable {
    private static let maxFPS: Double = 25.0
    private static let minFPS: Double = 10.0
    private static let minShortSide: Int = 100
    private static let maxAttempts: Int = 8

    public init() {}

    public func makeGIF(_ request: GifRequest) async throws -> URL {
        let result = try await makeGIFDetailed(request, onProgress: { _ in })
        return result.outputURL
    }

    public func makeGIFDetailed(
        _ request: GifRequest,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> GifResult {
        try await runUtilityTask {
            try Task.checkCancellationOrThrowMediaCancelled()

            let fm = FileManager.default
            guard fm.fileExists(atPath: request.sourceVideoURL.path) else {
                throw MediaKitError.unreadableInput("源视频文件不存在：\(request.sourceVideoURL.lastPathComponent)")
            }

            let asset = AVURLAsset(url: request.sourceVideoURL)
            guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                throw MediaKitError.missingTrack("video")
            }

            let naturalSize = try await videoTrack.load(.naturalSize)
            let preferredTransform = try await videoTrack.load(.preferredTransform)
            let displaySize = naturalSize.applying(preferredTransform)
            let origWidth = max(1, Int(abs(displaySize.width).rounded()))
            let origHeight = max(1, Int(abs(displaySize.height).rounded()))

            let rawFPS = Double(try await videoTrack.load(.nominalFrameRate))
            let srcFPS = rawFPS > 0 ? rawFPS : 15.0

            let durationCM = try await asset.load(.duration)
            let durationSeconds = (durationCM.isNumeric && durationCM.seconds.isFinite && durationCM.seconds > 0)
                ? durationCM.seconds
                : 0.1

            let maxBytes = max(0, request.maxBytes)
            var plan = GifPlan.initial(
                width: origWidth,
                height: origHeight,
                srcFPS: srcFPS,
                duration: durationSeconds,
                maxBytes: maxBytes
            )

            let parentDir = request.outputGIFURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: parentDir.path) {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }

            let tempDir = fm.temporaryDirectory.appendingPathComponent("mediakit-gif-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempDir) }

            var finalTempURL: URL?
            var finalSize: Int64 = 0
            var finalWidth = origWidth
            var finalHeight = origHeight
            var finalFPS = plan.fps

            for attempt in 0..<Self.maxAttempts {
                try Task.checkCancellationOrThrowMediaCancelled()

                let minScale = Double(Self.minShortSide) / Double(min(origWidth, origHeight))
                let clampedScale = min(1.0, max(plan.scale, min(1.0, minScale)))
                let gifWidth = max(1, Int((Double(origWidth) * clampedScale).rounded()))
                let gifHeight = max(1, Int((Double(origHeight) * clampedScale).rounded()))

                let attemptURL = tempDir.appendingPathComponent("try-\(attempt).gif")
                let progressBase = Double(attempt) / Double(Self.maxAttempts)
                let progressSpan = 0.9 / Double(Self.maxAttempts)

                let bytesWritten = try await encodeGIF(
                    asset: asset,
                    duration: durationSeconds,
                    width: gifWidth,
                    height: gifHeight,
                    fps: plan.fps,
                    maxColors: plan.colors,
                    outputURL: attemptURL,
                    // Full-size frames of a long clip can need more than 1 GB of memory.
                    frameDirectory: maxBytes == 0 ? tempDir : nil,
                    onFrameProgress: { fraction in
                        onProgress(min(0.95, progressBase + fraction * progressSpan))
                    }
                )

                finalTempURL = attemptURL
                finalSize = bytesWritten
                finalWidth = gifWidth
                finalHeight = gifHeight
                finalFPS = plan.fps

                let reachedMinimum = plan.fps <= Self.minFPS && min(gifWidth, gifHeight) <= Self.minShortSide
                if maxBytes == 0 || bytesWritten <= Int64(maxBytes) || attempt == Self.maxAttempts - 1 || reachedMinimum {
                    break
                }

                let overRatio = Double(bytesWritten) / Double(maxBytes)
                plan = plan.shrunk(over: overRatio)
            }

            guard let producedURL = finalTempURL else {
                throw MediaKitError.writerFailed("未能生成 GIF 文件")
            }

            try Task.checkCancellationOrThrowMediaCancelled()

            if fm.fileExists(atPath: request.outputGIFURL.path) {
                try fm.removeItem(at: request.outputGIFURL)
            }
            try fm.moveItem(at: producedURL, to: request.outputGIFURL)

            let note = Self.compressionNote(
                origWidth: origWidth,
                origHeight: origHeight,
                origFPS: min(srcFPS, Self.maxFPS),
                gifWidth: finalWidth,
                gifHeight: finalHeight,
                gifFPS: finalFPS,
                maxBytes: maxBytes
            )

            onProgress(1.0)
            return GifResult(
                outputURL: request.outputGIFURL,
                fileSizeBytes: finalSize,
                note: note
            )
        }
    }

    // MARK: - Compression Plan (mirrors app/gif.py)

    struct GifPlan: Equatable {
        var colors: Int
        var fps: Double
        var scale: Double

        static func initial(
            width: Int,
            height: Int,
            srcFPS: Double,
            duration: Double,
            maxBytes: Int
        ) -> GifPlan {
            let fps = min(srcFPS > 0 ? srcFPS : 15.0, ImageIOGifMaker.maxFPS)
            let base = GifPlan(colors: 256, fps: fps, scale: 1.0)
            guard maxBytes > 0 else { return base }
            let over = Double(width) * Double(height) * fps * duration * 0.3 / Double(maxBytes)
            return over > 4.0 ? base.shrunk(over: over / 2.0) : base
        }

        func shrunk(over: Double) -> GifPlan {
            var left = over
            var nextColors = colors
            var nextFPS = fps
            var nextScale = scale

            if nextColors > 128 {
                nextColors = 128
                left *= 0.78
            }
            if left > 1.0 && nextFPS > ImageIOGifMaker.minFPS {
                let candidate = max(ImageIOGifMaker.minFPS, nextFPS / left)
                left *= pow(candidate / nextFPS, 0.8)
                nextFPS = candidate
            }
            if left > 1.0 {
                nextScale *= 0.96 / sqrt(left)
            }
            return GifPlan(colors: nextColors, fps: nextFPS, scale: nextScale)
        }
    }

    static func compressionNote(
        origWidth: Int,
        origHeight: Int,
        origFPS: Double,
        gifWidth: Int,
        gifHeight: Int,
        gifFPS: Double,
        maxBytes: Int
    ) -> String {
        guard maxBytes > 0 else { return "" }
        var cuts: [String] = []
        if Double(gifWidth) < Double(origWidth) * 0.85 {
            cuts.append("画面从 \(origWidth)×\(origHeight) 缩小到 \(gifWidth)×\(gifHeight)")
        }
        if origFPS > 0 && gifFPS < origFPS * 0.7 {
            cuts.append("每秒 \(Int(origFPS.rounded())) 帧减到 \(Int(gifFPS.rounded())) 帧")
        }
        guard !cuts.isEmpty else { return "" }
        let limitText = maxBytes >= 1_000_000 ? "1 MB" : "\(max(1, maxBytes / 1024)) KB"
        return "为了压到 \(limitText) 以内，\(cuts.joined(separator: "、"))。想要更清楚的：重新选「原尺寸」；或者下载「MP4 视频」，交给 ChatGPT、Claude 这类 AI，让它转成 GIF 并压缩"
    }

    // MARK: - ImageIO GIF Encoding

    private func encodeGIF(
        asset: AVAsset,
        duration: Double,
        width: Int,
        height: Int,
        fps: Double,
        maxColors: Int,
        outputURL: URL,
        frameDirectory: URL?,
        onFrameProgress: (Double) -> Void
    ) async throws -> Int64 {
        let frameCount = max(1, Int((duration * fps).rounded()))
        let frameDelay = max(0.02, (duration / Double(frameCount) * 100.0).rounded() / 100.0)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: width, height: height)

        var frames: [GifFrame] = []
        frames.reserveCapacity(frameCount)

        for i in 0..<frameCount {
            try Task.checkCancellationOrThrowMediaCancelled()
            let seconds = min(Double(i) / fps, max(0, duration - 0.005))
            let cmTime = CMTime(seconds: seconds, preferredTimescale: 600)
            if let (cgImage, _) = try? await generator.image(at: cmTime) {
                let processed = Self.prepareFrame(cgImage, targetWidth: width, targetHeight: height, maxColors: maxColors)
                if let frameDirectory {
                    let url = frameDirectory.appendingPathComponent("frame-\(i).png")
                    try autoreleasepool { try Self.writePNG(processed, to: url) }
                    frames.append(.file(url))
                } else {
                    frames.append(.image(processed))
                }
            }
            onFrameProgress(Double(i + 1) / Double(frameCount) * 0.8)
        }

        guard !frames.isEmpty else {
            throw MediaKitError.unreadableInput("无法从视频中提取画面帧")
        }

        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL,
            UTType.gif.identifier as CFString,
            frames.count,
            nil
        ) else {
            throw MediaKitError.writerFailed("无法创建 GIF 写入目标")
        }

        let gifFileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(destination, gifFileProperties as CFDictionary)

        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: frameDelay,
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay
            ]
        ]

        for (index, frame) in frames.enumerated() {
            try Task.checkCancellationOrThrowMediaCancelled()
            switch frame {
            case .image(let image):
                CGImageDestinationAddImage(destination, image, frameProperties as CFDictionary)
            case .file(let url):
                let options = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else {
                    throw MediaKitError.writerFailed("无法读取临时画面帧")
                }
                CGImageDestinationAddImageFromSource(destination, source, 0, frameProperties as CFDictionary)
            }
            onFrameProgress(0.8 + Double(index + 1) / Double(frames.count) * 0.2)
        }

        guard CGImageDestinationFinalize(destination) else {
            throw MediaKitError.writerFailed("ImageIO 完成 GIF 编码失败")
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: outputURL.path)
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    private enum GifFrame {
        case image(CGImage)
        case file(URL)
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else {
            throw MediaKitError.writerFailed("无法保存临时画面帧")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw MediaKitError.writerFailed("无法保存临时画面帧")
        }
    }

    /// Resizes frame to exact `(targetWidth, targetHeight)` and applies 5×5×5 (125-color) ordered
    /// quantization when `maxColors <= 128` so ImageIO emits a smaller 7-bit LZW color table.
    private static func prepareFrame(
        _ image: CGImage,
        targetWidth: Int,
        targetHeight: Int,
        maxColors: Int
    ) -> CGImage {
        let needsResize = image.width != targetWidth || image.height != targetHeight
        let needsColorReduction = maxColors <= 128
        guard needsResize || needsColorReduction else {
            return image
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerRow = targetWidth * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * targetHeight)

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &pixels,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))

        if needsColorReduction {
            // 4x4 Bayer matrix scaled to [-12, +11] for gentle dithering into 5 levels/channel (125 <= 128 colors).
            let bayer4x4: [Int] = [
                -12,  4, -8,  8,
                 12, -4, 16,  0,
                 -6, 10,-10,  6,
                 14, -2,  2, -14
            ]
            for y in 0..<targetHeight {
                let rowOffset = y * bytesPerRow
                let bayerRow = (y & 3) * 4
                for x in 0..<targetWidth {
                    let p = rowOffset + x * 4
                    let d = bayer4x4[bayerRow + (x & 3)]
                    pixels[p]     = quantize5(Int(pixels[p]) + d)
                    pixels[p + 1] = quantize5(Int(pixels[p + 1]) + d)
                    pixels[p + 2] = quantize5(Int(pixels[p + 2]) + d)
                    pixels[p + 3] = 255
                }
            }
        }

        return ctx.makeImage() ?? image
    }

    @inline(__always)
    private static func quantize5(_ value: Int) -> UInt8 {
        let clamped = max(0, min(255, value))
        // Map 0..255 to 5 discrete levels: 0, 64, 128, 191, 255 (5*5*5 = 125 colors <= 128).
        let level = (clamped * 4 + 127) / 255
        switch level {
        case 0: return 0
        case 1: return 64
        case 2: return 128
        case 3: return 191
        default: return 255
        }
    }
}
