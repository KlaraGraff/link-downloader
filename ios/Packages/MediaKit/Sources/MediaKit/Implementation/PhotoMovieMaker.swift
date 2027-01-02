@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// Turns one picture into a silent H.264 video as long as a sound file. The usual merge step then adds the sound
/// unchanged. Same picture limits as the other versions: long side 1920, short side 1080, never enlarged.
public enum PhotoMovieMaker {
    private static let framesPerSecond = 4.0
    /// Video encoders refuse very small pictures; those get a black border.
    private static let smallestSide = 128

    public static func make(
        photo: URL, audio: URL, output: URL,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> URL {
        let duration = try await soundDuration(audio)
        let (buffer, width, height) = try frame(photo)
        try checkCancelled()
        try? FileManager.default.removeItem(at: output)
        do {
            try await write(buffer, width: width, height: height, duration: duration, to: output, onProgress: onProgress)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error is CancellationError ? MediaKitError.cancelled : error
        }
        return output
    }

    private static func checkCancelled() throws {
        if Task.isCancelled { throw MediaKitError.cancelled }
    }

    static func failure(_ error: Error?, _ text: String) -> MediaKitError {
        if (error as? AVError)?.code == .operationInterrupted { return .interrupted }
        return .writerFailed(error?.localizedDescription ?? text)
    }

    private static func soundDuration(_ audio: URL) async throws -> CMTime {
        let asset = AVURLAsset(url: audio)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let range = try? await track.load(.timeRange), range.duration.isNumeric, range.duration.seconds > 0 else {
            try checkCancelled()
            throw MediaKitError.unreadableInput("读不出完整的配乐，请重新下载")
        }
        return range.duration
    }

    static func fit(width: Int, height: Int) -> (width: Int, height: Int) {
        let scale = min(1, 1920 / Double(max(width, height)), 1080 / Double(min(width, height)))
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    private static func frame(_ photo: URL) throws -> (CVPixelBuffer, Int, Int) {
        guard let source = CGImageSourceCreateWithURL(photo as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = info[kCGImagePropertyPixelWidth] as? Int, rawWidth > 0,
              let rawHeight = info[kCGImagePropertyPixelHeight] as? Int, rawHeight > 0 else {
            throw MediaKitError.unreadableInput("读不出图片，请重新下载")
        }
        let limit = fit(width: rawWidth, height: rawHeight)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(limit.width, limit.height)
        ]
        guard let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw MediaKitError.unreadableInput("读不出图片，请重新下载")
        }
        // H.264 needs even sides.
        func side(_ value: Int) -> Int { max(smallestSide, (value + 1) / 2 * 2) }
        let width = side(picture.width), height = side(picture.height)
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferCGBitmapContextCompatibilityKey: true] as [CFString: Any]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &made)
        guard let buffer = made, let space = CGColorSpace(name: CGColorSpace.itur_709) else {
            throw MediaKitError.writerFailed("无法准备视频画面")
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw MediaKitError.writerFailed("无法准备视频画面") }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // One odd row or column is stretched away; a small picture sits in the middle.
        let drawn = CGSize(width: picture.width < smallestSide ? picture.width : width,
                           height: picture.height < smallestSide ? picture.height : height)
        context.draw(picture, in: CGRect(x: (width - Int(drawn.width)) / 2, y: (height - Int(drawn.height)) / 2,
                                         width: Int(drawn.width), height: Int(drawn.height)))
        return (buffer, width, height)
    }

    private static func write(
        _ buffer: CVPixelBuffer, width: Int, height: Int, duration: CMTime, to output: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(256_000, width * height),
                AVVideoMaxKeyFrameIntervalDurationKey: 8
            ]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
        guard writer.canAdd(input) else { throw MediaKitError.unsupportedFormat("无法编码照片视频") }
        writer.add(input)
        guard writer.startWriting() else {
            throw failure(writer.error, "无法创建视频文件")
        }
        writer.startSession(atSourceTime: .zero)
        do {
            let frames = max(2, Int((duration.seconds * framesPerSecond).rounded(.up)))
            for index in 0..<frames {
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                try checkCancelled()
                let time = CMTime(seconds: duration.seconds * Double(index) / Double(frames), preferredTimescale: 90_000)
                guard adaptor.append(buffer, withPresentationTime: time) else {
                    throw failure(writer.error, "写入视频画面失败")
                }
                onProgress(Double(index + 1) / Double(frames))
            }
        } catch {
            writer.cancelWriting()
            throw error
        }
        input.markAsFinished()
        // The last picture lasts until the sound ends.
        writer.endSession(atSourceTime: duration)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw failure(writer.error, "视频没有写完")
        }
    }
}
