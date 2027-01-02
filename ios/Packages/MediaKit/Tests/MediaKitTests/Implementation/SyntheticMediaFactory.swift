@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import MediaKit

/// Pure-AVFoundation media synthesizer for unit tests (zero external ffmpeg dependency).
enum SyntheticMediaFactory {
    /// Generates a real H.264 or HEVC video-only MP4 with animated frames.
    static func makeVideoMP4(
        at url: URL,
        codec: AVVideoCodecType = .h264,
        width: Int = 320,
        height: Int = 180,
        fps: Int32 = 24,
        durationSeconds: Double = 2.0,
        fragmentInterval: CMTime? = nil,
        bitRate: Int = 800_000
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        if let fragmentInterval {
            writer.movieFragmentInterval = fragmentInterval
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoMaxKeyFrameIntervalKey: Int(fps)
            ]
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false

        let pixelBufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pixelBufferAttrs
        )

        guard writer.canAdd(input) else {
            throw MediaKitError.unsupportedFormat("无法添加合成视频轨 \(codec.rawValue)")
        }
        writer.add(input)

        guard writer.startWriting() else {
            throw writer.error ?? MediaKitError.writerFailed("合成视频 startWriting 失败")
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = max(1, Int((durationSeconds * Double(fps)).rounded()))
        let queue = DispatchQueue(label: "test.synth.video.\(UUID().uuidString)", qos: .utility)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            final class FrameCursor: @unchecked Sendable {
                var index = 0
                var finished = false
            }
            let cursor = FrameCursor()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData && !cursor.finished {
                    if cursor.index >= totalFrames {
                        cursor.finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    let pts = CMTime(value: CMTimeValue(cursor.index), timescale: fps)
                    if let pb = makeAnimatedPixelBuffer(
                        pool: adaptor.pixelBufferPool,
                        width: width,
                        height: height,
                        frameIndex: cursor.index,
                        totalFrames: totalFrames
                    ) {
                        _ = adaptor.append(pb, withPresentationTime: pts)
                    }
                    cursor.index += 1
                }
            }
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? MediaKitError.writerFailed("合成视频 finishWriting 失败")
        }
    }

    /// Generates a real AAC audio-only M4A containing a clean sine wave.
    static func makeAudioM4A(
        at url: URL,
        sampleRate: Double = 44_100,
        durationSeconds: Double = 2.0
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ]

        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw MediaKitError.unsupportedFormat("无法添加合成 AAC 音频轨")
        }
        writer.add(input)

        guard writer.startWriting() else {
            throw writer.error ?? MediaKitError.writerFailed("合成音频 startWriting 失败")
        }
        writer.startSession(atSourceTime: .zero)

        let samplesPerBuffer = 1024
        let totalSamples = Int((durationSeconds * sampleRate).rounded())
        let queue = DispatchQueue(label: "test.synth.audio.\(UUID().uuidString)", qos: .utility)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            final class AudioCursor: @unchecked Sendable {
                var written = 0
                var finished = false
            }
            let cursor = AudioCursor()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData && !cursor.finished {
                    if cursor.written >= totalSamples {
                        cursor.finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    let count = min(samplesPerBuffer, totalSamples - cursor.written)
                    if let sampleBuffer = makePCMSampleBuffer(
                        startSample: cursor.written,
                        frameCount: count,
                        sampleRate: sampleRate
                    ) {
                        _ = input.append(sampleBuffer)
                    }
                    cursor.written += count
                }
            }
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? MediaKitError.writerFailed("合成音频 finishWriting 失败")
        }
    }

    /// Generates a real muxed MP4 (video + audio), optionally fragmented (`movieFragmentInterval != nil`).
    static func makeMuxedMP4(
        at url: URL,
        codec: AVVideoCodecType = .h264,
        width: Int = 320,
        height: Int = 180,
        fps: Int32 = 24,
        durationSeconds: Double = 3.0,
        fragmentInterval: CMTime? = nil
    ) async throws {
        let dir = url.deletingLastPathComponent()
        let vURL = dir.appendingPathComponent("tmp-v-\(UUID().uuidString).mp4")
        let aURL = dir.appendingPathComponent("tmp-a-\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: vURL)
            try? FileManager.default.removeItem(at: aURL)
        }

        try await makeVideoMP4(at: vURL, codec: codec, width: width, height: height, fps: fps, durationSeconds: durationSeconds)
        try await makeAudioM4A(at: aURL, durationSeconds: durationSeconds)

        if let fragmentInterval {
            try await muxWithFragmentInterval(videoURL: vURL, audioURL: aURL, outputURL: url, fragmentInterval: fragmentInterval)
        } else {
            let muxer = AVFoundationMuxer()
            _ = try await muxer.merge(MuxRequest(videoURL: vURL, audioURL: aURL, outputURL: url), onProgress: { _ in })
        }
    }

    /// Generates a valid JPEG or PNG still image.
    static func makeStillImage(at url: URL, width: Int = 160, height: Int = 120, uti: UTType = .jpeg) throws {
        try? FileManager.default.removeItem(at: url)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw MediaKitError.writerFailed("无法创建测试画布")
        }

        ctx.setFillColor(red: 0.18, green: 0.52, blue: 0.85, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 0.95, green: 0.72, blue: 0.22, alpha: 1.0)
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))

        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, uti.identifier as CFString, 1, nil) else {
            throw MediaKitError.writerFailed("无法创建测试图片")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw MediaKitError.writerFailed("测试图片写入失败")
        }
    }

    /// Builds a valid 32-byte `dvcC` Dolby Vision configuration box.
    /// - Parameters:
    ///   - profile: Dolby Vision profile (e.g. `8` for HDR10-compatible, `5` for proprietary IPT).
    ///   - blSignalCompatibilityID: 4-bit compatibility ID (e.g. `1` for HDR10, `0` for non-compatible).
    static func makeDolbyVisionBox(
        boxType: String = "dvcC",
        profile: UInt8 = 8,
        level: UInt8 = 6,
        blSignalCompatibilityID: UInt8 = 1
    ) -> Data {
        var box = Data(repeating: 0, count: 32)
        // Size = 32 (big-endian)
        box[3] = 32
        // FourCC
        let typeBytes = Array(boxType.utf8)
        for i in 0..<4 { box[4 + i] = typeBytes[i] }
        // dv_version_major = 1, dv_version_minor = 0
        box[8] = 1
        box[9] = 0
        // byte 10: profile (7 bits) << 1 | level MSB (1 bit)
        box[10] = (profile << 1) | ((level >> 5) & 0x01)
        // byte 11: level lower 5 bits << 3 | rpu(1) | el(0) | bl(1)
        box[11] = ((level & 0x1F) << 3) | 0b101
        // byte 12: bl_signal_compatibility_id (4 bits) << 4
        box[12] = (blSignalCompatibilityID & 0x0F) << 4
        return box
    }

    // MARK: - Private Helpers

    private static func muxWithFragmentInterval(
        videoURL: URL,
        audioURL: URL,
        outputURL: URL,
        fragmentInterval: CMTime
    ) async throws {
        try? FileManager.default.removeItem(at: outputURL)
        let vAsset = AVURLAsset(url: videoURL)
        let aAsset = AVURLAsset(url: audioURL)
        let vTrack = try await vAsset.loadTracks(withMediaType: .video).first!
        let aTrack = try await aAsset.loadTracks(withMediaType: .audio).first!

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.movieFragmentInterval = fragmentInterval

        let vReader = try AVAssetReader(asset: vAsset)
        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
        vReader.add(vOut)
        let vHint = try await vTrack.load(.formatDescriptions).first
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vHint)
        writer.add(vIn)

        let aReader = try AVAssetReader(asset: aAsset)
        let aOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil)
        aReader.add(aOut)
        let aHint = try await aTrack.load(.formatDescriptions).first
        let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aHint)
        writer.add(aIn)

        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        vReader.startReading()
        aReader.startReading()

        let group = DispatchGroup()
        for (idx, pair) in [(vOut, vIn), (aOut, aIn)].enumerated() {
            group.enter()
            let q = DispatchQueue(label: "test.fmp4.\(idx).\(UUID().uuidString)", qos: .utility)
            final class Done: @unchecked Sendable { var value = false }
            let done = Done()
            pair.1.requestMediaDataWhenReady(on: q) {
                while pair.1.isReadyForMoreMediaData && !done.value {
                    if let buf = pair.0.copyNextSampleBuffer() {
                        if !pair.1.append(buf) {
                            done.value = true
                            pair.1.markAsFinished()
                            group.leave()
                            return
                        }
                    } else {
                        done.value = true
                        pair.1.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        }

        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            group.notify(queue: DispatchQueue.global(qos: .utility)) { c.resume() }
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? MediaKitError.writerFailed("fMP4 合成失败")
        }
    }

    private static func makeAnimatedPixelBuffer(
        pool: CVPixelBufferPool?,
        width: Int,
        height: Int,
        frameIndex: Int,
        totalFrames: Int
    ) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        } else {
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        }
        guard let pb = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        let phase = Double(frameIndex) / Double(max(1, totalFrames))
        let barX = Int(phase * Double(width))
        let barWidth = max(12, width / 8)
        let frameShift = (frameIndex * 11) & 0xFF

        for y in 0..<height {
            let row = ptr + y * bytesPerRow
            let gy = (y * 255 / max(1, height))
            for x in 0..<width {
                let p = x * 4
                let inBar = (x >= barX && x < barX + barWidth) || (x + width >= barX && x + width < barX + barWidth)
                if inBar {
                    row[p]     = UInt8((255 - gy) & 0xFF) // B
                    row[p + 1] = UInt8((200 + frameShift / 4) & 0xFF) // G
                    row[p + 2] = UInt8((240) & 0xFF) // R
                    row[p + 3] = 255
                } else {
                    let gx = (x * 255 / max(1, width))
                    let checker = (((x / 16) + (y / 16) + frameIndex) & 1) == 0 ? 40 : 0
                    row[p]     = UInt8((gx + frameShift) & 0xFF) // B
                    row[p + 1] = UInt8((gy + checker) & 0xFF) // G
                    row[p + 2] = UInt8(((gx ^ gy) + frameShift) & 0xFF) // R
                    row[p + 3] = 255
                }
            }
        }
        return pb
    }

    private static func makePCMSampleBuffer(
        startSample: Int,
        frameCount: Int,
        sampleRate: Double
    ) -> CMSampleBuffer? {
        let channels: UInt32 = 2
        let bytesPerSample = MemoryLayout<Int16>.size
        let bytesPerFrame = Int(channels) * bytesPerSample
        let dataLength = frameCount * bytesPerFrame

        var samples = [Int16](repeating: 0, count: frameCount * Int(channels))
        let freq = 440.0
        for i in 0..<frameCount {
            let t = Double(startSample + i) / sampleRate
            let value = Int16(sin(2.0 * .pi * freq * t) * 12_000.0)
            samples[i * 2] = value
            samples[i * 2 + 1] = value
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(bytesPerFrame),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerFrame),
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else {
            return nil
        }

        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataLength,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else {
            return nil
        }

        let copyStatus = samples.withUnsafeBytes { rawBuf -> OSStatus in
            guard let addr = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: addr,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: dataLength
            )
        }
        guard copyStatus == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: CMTime(value: CMTimeValue(startSample), timescale: CMTimeScale(sampleRate)),
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr else {
            return nil
        }
        return sampleBuffer
    }
}
