@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import Metal
import VideoToolbox
import os

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Foreground / Background Safety Policy

/// Controls how `MetalDanmakuComposer` reacts if the app enters the background during GPU rendering.
public enum DanmakuBackgroundPolicy: Sendable, Equatable {
    /// Immediately stop submitting GPU commands, clean up partial output, and report a user-friendly
    /// error prompting the user to resume in the foreground.
    case failSafely
    /// Pause before submitting the next GPU frame and wait up to `timeoutSeconds` for foreground
    /// return; if the timeout expires or the task is cancelled, abort safely and clean up output.
    case pauseUntilForeground(timeoutSeconds: Double)
}

/// Injectable foreground-state monitor so GPU background-entry protection can be tested deterministically.
public protocol DanmakuForegroundMonitor: Sendable {
    func isInBackground() async -> Bool
    func observe(
        onDidEnterBackground: @escaping @Sendable () -> Void,
        onWillEnterForeground: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void
}

/// Default platform monitor backed by `UIApplication` lifecycle notifications on iOS.
public struct SystemForegroundMonitor: DanmakuForegroundMonitor, Sendable {
    public init() {}

    public func isInBackground() async -> Bool {
        #if canImport(UIKit)
        await MainActor.run {
            UIApplication.shared.applicationState == .background
        }
        #else
        return false
        #endif
    }

    public func observe(
        onDidEnterBackground: @escaping @Sendable () -> Void,
        onWillEnterForeground: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void {
        #if canImport(UIKit)
        let center = NotificationCenter.default
        let bgToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { _ in
            onDidEnterBackground()
        }
        let fgToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { _ in
            onWillEnterForeground()
        }
        final class TokenBox: @unchecked Sendable {
            let lock = OSAllocatedUnfairLock<Bool>(initialState: false)
            let bg: NSObjectProtocol
            let fg: NSObjectProtocol
            init(bg: NSObjectProtocol, fg: NSObjectProtocol) {
                self.bg = bg
                self.fg = fg
            }
            func cancel() {
                let alreadyCancelled = lock.withLock { state -> Bool in
                    if state { return true }
                    state = true
                    return false
                }
                guard !alreadyCancelled else { return }
                NotificationCenter.default.removeObserver(bg)
                NotificationCenter.default.removeObserver(fg)
            }
        }
        let box = TokenBox(bg: bgToken, fg: fgToken)
        return { box.cancel() }
        #else
        return {}
        #endif
    }
}

// MARK: - Encoding Plan & Capability Heuristic

/// Resolved hardware encoding parameters for a single danmaku render attempt.
public struct DanmakuEncodingPlan: Sendable, Equatable {
    public let codec: AVVideoCodecType
    public let width: Int
    public let height: Int
    public let fps: Int
    public let note: String

    public var isHEVC: Bool {
        codec == .hevc
    }

    public var renderSize: CGSize {
        CGSize(width: width, height: height)
    }

    public init(
        codec: AVVideoCodecType,
        width: Int,
        height: Int,
        fps: Int,
        note: String = ""
    ) {
        self.codec = codec
        self.width = max(2, (width / 2) * 2)
        self.height = max(2, (height / 2) * 2)
        self.fps = max(1, min(120, fps))
        self.note = note
    }
}

/// Computes an ordered candidate list of encoding plans (60/120 fps, HEVC fallback, resolution fallback).
public enum DanmakuEncoderPlanner {
    public static func isHEVCEncodeLikelySupported() -> Bool {
        #if targetEnvironment(simulator)
        // VideoToolbox software/hardware HEVC availability varies across Simulator runtimes;
        // we also verify with AVAssetWriter.canApply at runtime before committing.
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) || true
        #else
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        #endif
    }

    /// Builds ordered candidate plans from most preferred to safest fallback.
    public static func buildPlans(
        displayWidth: Int,
        displayHeight: Int,
        sourceFPS: Double,
        isHDR: Bool,
        options: DanmakuRenderOptions,
        hevcSupported: Bool = isHEVCEncodeLikelySupported()
    ) -> [DanmakuEncodingPlan] {
        let w = max(2, (displayWidth / 2) * 2)
        let h = max(2, (displayHeight / 2) * 2)
        let normalizedSourceFPS = sourceFPS.isFinite && sourceFPS >= 1
            ? max(1, min(120, Int(sourceFPS.rounded())))
            : 30
        let wantFPS = options.targetFPS > 0
            ? max(1, min(120, options.targetFPS))
            : normalizedSourceFPS

        var plans: [DanmakuEncodingPlan] = []

        func appendUnique(_ plan: DanmakuEncodingPlan) {
            let exists = plans.contains {
                $0.codec == plan.codec && $0.width == plan.width && $0.height == plan.height && $0.fps == plan.fps
            }
            if !exists {
                plans.append(plan)
            }
        }

        let shortSide = min(w, h)
        let resLabel = resolutionLabel(shortSide: shortSide)

        // HDR sources fall back to HEVC (if allowed) or source-rate H.264.
        if isHDR && options.allowHEVCFallback && hevcSupported {
            appendUnique(DanmakuEncodingPlan(
                codec: .hevc,
                width: w,
                height: h,
                fps: min(wantFPS, 60),
                note: wantFPS > 60 ? "HDR 视频弹幕版按 60 帧 H.265 生成" : "HDR 视频弹幕版使用 H.265 编码"
            ))
        }

        // 1. Primary resolution at requested FPS
        if supportsH264(width: w, height: h, fps: wantFPS) {
            appendUnique(DanmakuEncodingPlan(codec: .h264, width: w, height: h, fps: wantFPS, note: ""))
            if options.allowHEVCFallback && hevcSupported && supportsHEVC(width: w, height: h, fps: wantFPS) {
                appendUnique(DanmakuEncodingPlan(
                    codec: .hevc,
                    width: w,
                    height: h,
                    fps: wantFPS,
                    note: "H.264 编码失败，已自动回退至 H.265 编码"
                ))
            }
        } else {
            // H.264 cannot encode this resolution at requested FPS (e.g. 4K @ 120fps)
            if options.allowHEVCFallback && hevcSupported && supportsHEVC(width: w, height: h, fps: wantFPS) {
                appendUnique(DanmakuEncodingPlan(
                    codec: .hevc,
                    width: w,
                    height: h,
                    fps: wantFPS,
                    note: "H.264 编码器不支持 \(resLabel) \(wantFPS) 帧，弹幕版改用 H.265 编码"
                ))
            }

            if wantFPS > 60 && options.preferFPSOverResolution {
                for targetShort in [1440, 1080, 720] where targetShort < shortSide {
                    let (sw, sh) = scaledDimensions(width: w, height: h, targetShortSide: targetShort)
                    if supportsH264(width: sw, height: sh, fps: wantFPS) {
                        appendUnique(DanmakuEncodingPlan(
                            codec: .h264,
                            width: sw,
                            height: sh,
                            fps: wantFPS,
                            note: "H.264 编码器不支持 \(resLabel) \(wantFPS) 帧：为保持 \(wantFPS) 帧，弹幕版降为 \(resolutionLabel(shortSide: targetShort))"
                        ))
                        break
                    } else if options.allowHEVCFallback && hevcSupported && supportsHEVC(width: sw, height: sh, fps: wantFPS) {
                        appendUnique(DanmakuEncodingPlan(
                            codec: .hevc,
                            width: sw,
                            height: sh,
                            fps: wantFPS,
                            note: "为保持 \(wantFPS) 帧，弹幕版降为 \(resolutionLabel(shortSide: targetShort))（H.265 编码）"
                        ))
                        break
                    }
                }
            }
        }

        // 2. Fallback to 60 fps if requested > 60 fps
        if wantFPS > 60 {
            if supportsH264(width: w, height: h, fps: 60) {
                appendUnique(DanmakuEncodingPlan(
                    codec: .h264,
                    width: w,
                    height: h,
                    fps: 60,
                    note: "H.264 编码器不支持 \(resLabel) \(wantFPS) 帧，弹幕版按 60 帧生成"
                ))
            }
            if options.allowHEVCFallback && hevcSupported && supportsHEVC(width: w, height: h, fps: 60) {
                appendUnique(DanmakuEncodingPlan(
                    codec: .hevc,
                    width: w,
                    height: h,
                    fps: 60,
                    note: "弹幕版已回退至 60 帧 H.265 编码"
                ))
            }
        }

        // 3. Final safety fallback at source frame rate (H.264, or downscaled 1080p if > 4K)
        let safeW: Int
        let safeH: Int
        if shortSide > 2160 {
            (safeW, safeH) = scaledDimensions(width: w, height: h, targetShortSide: 1080)
        } else {
            (safeW, safeH) = (w, h)
        }
        let fallbackFPS = min(normalizedSourceFPS, 60)
        appendUnique(DanmakuEncodingPlan(
            codec: .h264,
            width: safeW,
            height: safeH,
            fps: fallbackFPS,
            note: plans.isEmpty
                ? "当前设备编码器不支持 \(resLabel) \(wantFPS) 帧，弹幕按原帧率（\(fallbackFPS) 帧）生成"
                : "高帧率编码失败，已自动回退至原帧率（\(fallbackFPS) 帧）H.264"
        ))

        return plans
    }

    static func supportsH264(width: Int, height: Int, fps: Int) -> Bool {
        let shortSide = min(width, height)
        let longSide = max(width, height)
        guard shortSide <= 2160 && longSide <= 4096 else { return false }
        if fps > 60 {
            // H.264 hardware encoders on iOS reliably support 120 fps up to 1080p.
            return shortSide <= 1080 && longSide <= 1920 && fps <= 120
        }
        return fps <= 60
    }

    static func supportsHEVC(width: Int, height: Int, fps: Int) -> Bool {
        let shortSide = min(width, height)
        let longSide = max(width, height)
        return shortSide <= 2160 && longSide <= 4096 && fps <= 120
    }

    static func scaledDimensions(width: Int, height: Int, targetShortSide: Int) -> (Int, Int) {
        let factor = Double(targetShortSide) / Double(max(1, min(width, height)))
        let sw = max(2, Int((Double(width) * factor / 2.0).rounded()) * 2)
        let sh = max(2, Int((Double(height) * factor / 2.0).rounded()) * 2)
        return (sw, sh)
    }

    static func resolutionLabel(shortSide: Int) -> String {
        switch shortSide {
        case 4320...: return "8K"
        case 2160...: return "4K"
        case 1440...: return "1440p"
        default: return "\(shortSide)p"
        }
    }

    static func targetBitrate(
        width: Int,
        height: Int,
        fps: Int,
        isHEVC: Bool,
        sourceBitrateBitsPerSecond: Double
    ) -> Int {
        let shortSide = min(width, height)
        let floorBitrate: Double
        switch shortSide {
        case 2000...: floorBitrate = 20_000_000
        case 1400...: floorBitrate = 12_000_000
        case 1000...: floorBitrate = 6_000_000
        case 700...: floorBitrate = 4_000_000
        case 480...: floorBitrate = 2_500_000
        default: floorBitrate = 1_200_000
        }

        let base = max(floorBitrate, sourceBitrateBitsPerSecond * 1.6)
        let fpsFactor = pow(max(1.0, Double(fps)) / 30.0, 0.3)
        let codecFactor = isHEVC ? 0.65 : 1.0
        let scaled = base * fpsFactor * codecFactor
        return Int(min(60_000_000.0, max(floorBitrate * codecFactor, scaled)).rounded())
    }
}

// MARK: - MetalDanmakuComposer

/// Foreground Bilibili danmaku video burner using `AVMutableVideoComposition` custom compositing,
/// CoreImage / Metal GPU rendering, and hardware H.264 / HEVC `AVAssetWriter` encoding.
///
/// Audio tracks are copied passthrough (`outputSettings: nil`) concurrently on a dedicated `.utility` queue.
/// All heavy work executes off the main thread.
public final class MetalDanmakuComposer: DanmakuComposer, Sendable {
    private let foregroundMonitor: any DanmakuForegroundMonitor
    private let backgroundPolicy: DanmakuBackgroundPolicy
    private let forcedHEVCSupport: Bool?

    public init(
        foregroundMonitor: any DanmakuForegroundMonitor = SystemForegroundMonitor(),
        backgroundPolicy: DanmakuBackgroundPolicy = .failSafely
    ) {
        self.foregroundMonitor = foregroundMonitor
        self.backgroundPolicy = backgroundPolicy
        self.forcedHEVCSupport = nil
    }

    /// Internal initializer for deterministic testing of encoder planning and background handling.
    init(
        foregroundMonitor: any DanmakuForegroundMonitor,
        backgroundPolicy: DanmakuBackgroundPolicy,
        forcedHEVCSupport: Bool?
    ) {
        self.foregroundMonitor = foregroundMonitor
        self.backgroundPolicy = backgroundPolicy
        self.forcedHEVCSupport = forcedHEVCSupport
    }

    public func render(videoURL: URL, danmakuXMLURL: URL, outputURL: URL) async throws -> URL {
        let result = try await renderInternal(
            videoURL: videoURL,
            danmakuSourceURL: danmakuXMLURL,
            expectJSONOnly: false,
            outputURL: outputURL,
            options: DanmakuRenderOptions(),
            onProgress: { _ in }
        )
        return result.outputURL
    }

    public func renderWithLayout(
        videoURL: URL,
        danmakuLayoutJSONURL: URL,
        outputURL: URL,
        options: DanmakuRenderOptions,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> DanmakuRenderResult {
        try await renderInternal(
            videoURL: videoURL,
            danmakuSourceURL: danmakuLayoutJSONURL,
            expectJSONOnly: true,
            outputURL: outputURL,
            options: options,
            onProgress: onProgress
        )
    }

    // MARK: - Core Pipeline

    private func renderInternal(
        videoURL: URL,
        danmakuSourceURL: URL,
        expectJSONOnly: Bool,
        outputURL: URL,
        options: DanmakuRenderOptions,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> DanmakuRenderResult {
        if await foregroundMonitor.isInBackground() {
            throw MediaKitError.writerFailed("弹幕烧录需要前台 GPU 渲染，应用当前在后台，请回到前台后重试")
        }

        return try await runUtilityTask { [foregroundMonitor, backgroundPolicy, forcedHEVCSupport] in
            try Task.checkCancellationOrThrowMediaCancelled()

            guard FileManager.default.fileExists(atPath: videoURL.path) else {
                throw MediaKitError.unreadableInput("源视频文件不存在：\(videoURL.lastPathComponent)")
            }
            guard FileManager.default.fileExists(atPath: danmakuSourceURL.path) else {
                throw MediaKitError.unreadableInput("弹幕文件不存在：\(danmakuSourceURL.lastPathComponent)")
            }

            let sourceAsset = AVURLAsset(url: videoURL)
            guard let sourceVideoTrack = try await sourceAsset.loadTracks(withMediaType: .video).first else {
                throw MediaKitError.missingTrack("video")
            }
            let sourceAudioTrack = try await sourceAsset.loadTracks(withMediaType: .audio).first

            let naturalSize = try await sourceVideoTrack.load(.naturalSize)
            let preferredTransform = try await sourceVideoTrack.load(.preferredTransform)
            let displayRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
            let displayWidth = max(2, Int(abs(displayRect.width).rounded()))
            let displayHeight = max(2, Int(abs(displayRect.height).rounded()))

            let nominalFPS = Double((try? await sourceVideoTrack.load(.nominalFrameRate)) ?? 30)
            let trackRange = (try? await sourceVideoTrack.load(.timeRange))
            let assetDuration = (try? await sourceAsset.load(.duration)) ?? .zero
            let effectiveRange: CMTimeRange
            if let trackRange, trackRange.duration.isNumeric && trackRange.duration.seconds > 0 {
                effectiveRange = trackRange
            } else if assetDuration.isNumeric && assetDuration.seconds > 0 {
                effectiveRange = CMTimeRange(start: .zero, duration: assetDuration)
            } else {
                throw MediaKitError.unreadableInput("无法读取源视频时长")
            }

            let estimatedDataRate = Double((try? await sourceVideoTrack.load(.estimatedDataRate)) ?? 0)
            let formatDescs = (try? await sourceVideoTrack.load(.formatDescriptions)) ?? []
            let isHDR = formatDescs.contains { Self.isHDRFormat($0) }

            let layout: DanmakuLayout
            if expectJSONOnly {
                layout = try DanmakuLayoutParser.parseLayoutJSON(at: danmakuSourceURL)
            } else {
                layout = try DanmakuLayoutParser.parseAuto(
                    at: danmakuSourceURL,
                    videoWidth: displayWidth,
                    videoHeight: displayHeight,
                    displayAreaPercent: options.displayAreaPercent
                )
            }

            let hevcSupported = forcedHEVCSupport ?? DanmakuEncoderPlanner.isHEVCEncodeLikelySupported()
            let plans = DanmakuEncoderPlanner.buildPlans(
                displayWidth: displayWidth,
                displayHeight: displayHeight,
                sourceFPS: nominalFPS,
                isHDR: isHDR,
                options: options,
                hevcSupported: hevcSupported
            )

            let metalDevice = MTLCreateSystemDefaultDevice()
            let backendDesc = metalDevice.map { "Metal(\($0.name))" } ?? "CoreImage(Software)"
            var diagLines: [String] = [
                "source=\(displayWidth)x\(displayHeight)@\(String(format: "%.2f", nominalFPS))fps hdr=\(isHDR)",
                "danmaku=\(layout.items.count) canvas=\(layout.canvasWidth)x\(layout.canvasHeight)",
                "renderer=\(backendDesc) hevcSupported=\(hevcSupported)",
                "requested=fps:\(options.targetFPS) allowHEVC:\(options.allowHEVCFallback) preferFPS:\(options.preferFPSOverResolution)"
            ]

            var lastError: Error?
            var fallbackNotes: [String] = []

            for (attemptIndex, plan) in plans.enumerated() {
                try Task.checkCancellationOrThrowMediaCancelled()
                if await foregroundMonitor.isInBackground() {
                    throw MediaKitError.writerFailed("应用已进入后台，弹幕烧录已安全暂停；GPU 仅支持前台渲染，请回到前台后重试")
                }

                let bitrate = DanmakuEncoderPlanner.targetBitrate(
                    width: plan.width,
                    height: plan.height,
                    fps: plan.fps,
                    isHEVC: plan.isHEVC,
                    sourceBitrateBitsPerSecond: estimatedDataRate
                )
                diagLines.append("attempt[\(attemptIndex)]=\(plan.codec.rawValue) \(plan.width)x\(plan.height)@\(plan.fps)fps bitrate=\(bitrate / 1000)kbps")

                do {
                    try await Self.executePlan(
                        plan: plan,
                        bitrate: bitrate,
                        sourceAsset: sourceAsset,
                        sourceVideoTrack: sourceVideoTrack,
                        sourceAudioTrack: sourceAudioTrack,
                        videoTimeRange: effectiveRange,
                        naturalSize: naturalSize,
                        preferredTransform: preferredTransform,
                        layout: layout,
                        outputURL: outputURL,
                        metalDevice: metalDevice,
                        foregroundMonitor: foregroundMonitor,
                        backgroundPolicy: backgroundPolicy,
                        onProgress: onProgress
                    )

                    if !plan.note.isEmpty {
                        fallbackNotes.append(plan.note)
                    }
                    onProgress(1.0)
                    diagLines.append("selected=\(plan.codec.rawValue) \(plan.width)x\(plan.height)@\(plan.fps)fps")
                    return DanmakuRenderResult(
                        outputURL: outputURL,
                        note: fallbackNotes.joined(separator: "；"),
                        diagnostics: diagLines.joined(separator: "\n")
                    )
                } catch let mediaError as MediaKitError {
                    // Never swallow cancellation or background-entry safety aborts into a fallback retry.
                    if mediaError == .cancelled {
                        throw mediaError
                    }
                    if case .writerFailed(let msg) = mediaError, msg.contains("后台") {
                        throw mediaError
                    }
                    lastError = mediaError
                    diagLines.append("attempt[\(attemptIndex)]_failed=\(mediaError.localizedDescription)")
                    if attemptIndex + 1 < plans.count {
                        let nextPlan = plans[attemptIndex + 1]
                        fallbackNotes.append("\(plan.codec == .hevc ? "H.265" : "H.264") \(plan.fps) 帧编码失败，回退至 \(nextPlan.codec == .hevc ? "H.265" : "H.264") \(nextPlan.fps) 帧")
                    }
                } catch is CancellationError {
                    throw MediaKitError.cancelled
                } catch {
                    lastError = error
                    diagLines.append("attempt[\(attemptIndex)]_failed=\(error.localizedDescription)")
                }
            }

            throw lastError ?? MediaKitError.writerFailed("所有弹幕编码方案均执行失败")
        }
    }

    // MARK: - Single Attempt Execution

    private static func executePlan(
        plan: DanmakuEncodingPlan,
        bitrate: Int,
        sourceAsset: AVURLAsset,
        sourceVideoTrack: AVAssetTrack,
        sourceAudioTrack: AVAssetTrack?,
        videoTimeRange: CMTimeRange,
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        layout: DanmakuLayout,
        outputURL: URL,
        metalDevice: MTLDevice?,
        foregroundMonitor: any DanmakuForegroundMonitor,
        backgroundPolicy: DanmakuBackgroundPolicy,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellationOrThrowMediaCancelled()

        let parentDir = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: outputURL)

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        } catch {
            throw MediaKitError.writerFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        let compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoMaxKeyFrameIntervalKey: max(1, plan.fps * 2),
            AVVideoExpectedSourceFrameRateKey: plan.fps
        ]
        let videoOutputSettings: [String: Any] = [
            AVVideoCodecKey: plan.codec,
            AVVideoWidthKey: plan.width,
            AVVideoHeightKey: plan.height,
            AVVideoCompressionPropertiesKey: compressionProps
        ]

        guard writer.canApply(outputSettings: videoOutputSettings, forMediaType: .video) else {
            throw MediaKitError.unsupportedFormat("编码器不支持 \(plan.codec.rawValue) \(plan.width)x\(plan.height)@\(plan.fps)fps")
        }

        let videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoOutputSettings)
        videoWriterInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoWriterInput) else {
            throw MediaKitError.writerFailed("无法向输出容器添加视频轨")
        }
        writer.add(videoWriterInput)

        // Build AVMutableComposition for video + custom AVMutableVideoComposition
        let composition = AVMutableComposition()
        guard let compVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw MediaKitError.writerFailed("无法创建合成视频轨道")
        }
        do {
            try compVideoTrack.insertTimeRange(videoTimeRange, of: sourceVideoTrack, at: .zero)
        } catch {
            throw MediaKitError.unreadableInput("插入合成视频轨失败：\(error.localizedDescription)")
        }

        let renderDuration = compVideoTrack.timeRange.duration
        guard renderDuration.isNumeric && renderDuration.seconds > 0 else {
            throw MediaKitError.unreadableInput("合成视频时长无效")
        }

        let sourceTransform = computeCoreImageTransform(
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            renderSize: plan.renderSize
        )

        let session = DanmakuRenderSession(
            layout: layout,
            renderSize: plan.renderSize,
            metalDevice: metalDevice,
            backgroundPolicy: backgroundPolicy
        )

        let instruction = DanmakuVideoCompositionInstruction(
            timeRange: CMTimeRange(start: .zero, duration: renderDuration),
            sourceTrackID: compVideoTrack.trackID,
            sourceTransform: sourceTransform,
            session: session
        )

        let videoComposition = AVMutableVideoComposition()
        videoComposition.customVideoCompositorClass = DanmakuVideoCompositor.self
        videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(plan.fps))
        videoComposition.renderSize = plan.renderSize
        videoComposition.instructions = [instruction]

        let videoReader: AVAssetReader
        do {
            videoReader = try AVAssetReader(asset: composition)
        } catch {
            throw MediaKitError.unreadableInput("创建视频读取器失败：\(error.localizedDescription)")
        }

        let readerVideoSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let videoReaderOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [compVideoTrack],
            videoSettings: readerVideoSettings
        )
        videoReaderOutput.videoComposition = videoComposition
        videoReaderOutput.alwaysCopiesSampleData = false
        guard videoReader.canAdd(videoReaderOutput) else {
            throw MediaKitError.unreadableInput("无法添加弹幕合成读取输出")
        }
        videoReader.add(videoReaderOutput)

        // Optional passthrough audio reader & writer input
        var audioReader: AVAssetReader?
        var audioReaderOutput: AVAssetReaderTrackOutput?
        var audioWriterInput: AVAssetWriterInput?
        if let sourceAudioTrack {
            if let aReader = try? AVAssetReader(asset: sourceAsset) {
                let aOut = AVAssetReaderTrackOutput(track: sourceAudioTrack, outputSettings: nil)
                aOut.alwaysCopiesSampleData = false
                let aHint = (try? await sourceAudioTrack.load(.formatDescriptions))?.first
                let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aHint)
                aIn.expectsMediaDataInRealTime = false
                if aReader.canAdd(aOut), writer.canAdd(aIn) {
                    aReader.add(aOut)
                    writer.add(aIn)
                    audioReader = aReader
                    audioReaderOutput = aOut
                    audioWriterInput = aIn
                }
            }
        }

        // Observe background entry / foreground return for GPU safety
        let unsubscribeMonitor = foregroundMonitor.observe(
            onDidEnterBackground: { [session] in
                session.handleDidEnterBackground()
            },
            onWillEnterForeground: { [session] in
                session.handleWillEnterForeground()
            }
        )
        defer { unsubscribeMonitor() }

        let cleanupOnFailure = {
            session.cancel()
            videoReader.cancelReading()
            audioReader?.cancelReading()
            if writer.status == .writing {
                writer.cancelWriting()
            }
            try? FileManager.default.removeItem(at: outputURL)
        }

        guard writer.startWriting() else {
            let msg = writer.error?.localizedDescription ?? "AVAssetWriter startWriting 失败"
            cleanupOnFailure()
            throw MediaKitError.writerFailed(msg)
        }
        writer.startSession(atSourceTime: .zero)

        guard videoReader.startReading() else {
            let msg = videoReader.error?.localizedDescription ?? "视频合成读取启动失败"
            cleanupOnFailure()
            throw MediaKitError.unreadableInput(msg)
        }
        if let aReader = audioReader, !aReader.startReading() {
            let msg = aReader.error?.localizedDescription ?? "音频直通读取启动失败"
            cleanupOnFailure()
            throw MediaKitError.unreadableInput(msg)
        }

        final class PumpState: @unchecked Sendable {
            let lock = OSAllocatedUnfairLock<State>(initialState: State())
            struct State {
                var failureError: Error?
                var lastReportedProgress: Double = -1
                var lastReportTime: CFAbsoluteTime = 0
                var writtenVideoFrames: Int = 0
            }

            func recordFailure(_ error: Error) {
                lock.withLock { state in
                    if state.failureError == nil {
                        state.failureError = error
                    }
                }
            }

            func incrementVideoFrames() {
                lock.withLock { $0.writtenVideoFrames += 1 }
            }

            var writtenVideoFrames: Int {
                lock.withLock { $0.writtenVideoFrames }
            }

            var failureError: Error? {
                lock.withLock { $0.failureError }
            }

            func shouldReportProgress(_ progress: Double) -> Bool {
                let now = CFAbsoluteTimeGetCurrent()
                return lock.withLock { state in
                    if progress - state.lastReportedProgress >= 0.01 || now - state.lastReportTime >= 0.05 {
                        state.lastReportedProgress = progress
                        state.lastReportTime = now
                        return true
                    }
                    return false
                }
            }
        }

        final class PipelineBox: @unchecked Sendable {
            let writer: AVAssetWriter
            let videoReader: AVAssetReader
            let videoReaderOutput: AVAssetReaderVideoCompositionOutput
            let videoWriterInput: AVAssetWriterInput
            let audioReader: AVAssetReader?
            let audioReaderOutput: AVAssetReaderTrackOutput?
            let audioWriterInput: AVAssetWriterInput?

            init(
                writer: AVAssetWriter,
                videoReader: AVAssetReader,
                videoReaderOutput: AVAssetReaderVideoCompositionOutput,
                videoWriterInput: AVAssetWriterInput,
                audioReader: AVAssetReader?,
                audioReaderOutput: AVAssetReaderTrackOutput?,
                audioWriterInput: AVAssetWriterInput?
            ) {
                self.writer = writer
                self.videoReader = videoReader
                self.videoReaderOutput = videoReaderOutput
                self.videoWriterInput = videoWriterInput
                self.audioReader = audioReader
                self.audioReaderOutput = audioReaderOutput
                self.audioWriterInput = audioWriterInput
            }
        }

        let box = PipelineBox(
            writer: writer,
            videoReader: videoReader,
            videoReaderOutput: videoReaderOutput,
            videoWriterInput: videoWriterInput,
            audioReader: audioReader,
            audioReaderOutput: audioReaderOutput,
            audioWriterInput: audioWriterInput
        )

        let pumpState = PumpState()
        let totalSeconds = max(0.001, renderDuration.seconds)
        let group = DispatchGroup()

        let cancelAll: @Sendable () -> Void = {
            session.cancel()
            box.videoReader.cancelReading()
            box.audioReader?.cancelReading()
        }

        do {
            try await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    // Video pump on dedicated .utility serial queue
                    group.enter()
                    let videoQueue = DispatchQueue(label: "mediakit.danmaku.video.\(UUID().uuidString)", qos: .utility)
                    final class TrackDone: @unchecked Sendable { var finished = false }
                    let videoDone = TrackDone()

                    box.videoWriterInput.requestMediaDataWhenReady(on: videoQueue) {
                        while box.videoWriterInput.isReadyForMoreMediaData && !videoDone.finished {
                            if Task.isCancelled {
                                pumpState.recordFailure(MediaKitError.cancelled)
                                cancelAll()
                                videoDone.finished = true
                                box.videoWriterInput.markAsFinished()
                                group.leave()
                                return
                            }
                            if let abortErr = session.abortError {
                                pumpState.recordFailure(abortErr)
                                cancelAll()
                                videoDone.finished = true
                                box.videoWriterInput.markAsFinished()
                                group.leave()
                                return
                            }
                            if pumpState.failureError != nil {
                                videoDone.finished = true
                                box.videoWriterInput.markAsFinished()
                                group.leave()
                                return
                            }

                            autoreleasepool {
                                if let sampleBuffer = box.videoReaderOutput.copyNextSampleBuffer() {
                                    if !box.videoWriterInput.append(sampleBuffer) {
                                        let err = box.writer.error ?? MediaKitError.writerFailed("写入弹幕视频帧失败")
                                        pumpState.recordFailure(err)
                                        cancelAll()
                                        videoDone.finished = true
                                        box.videoWriterInput.markAsFinished()
                                        group.leave()
                                        return
                                    }
                                    pumpState.incrementVideoFrames()
                                    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
                                    if pts.isFinite {
                                        let progress = min(0.99, max(0.0, pts / totalSeconds))
                                        if pumpState.shouldReportProgress(progress) {
                                            onProgress(progress)
                                        }
                                    }
                                } else {
                                    if let abortErr = session.abortError {
                                        pumpState.recordFailure(abortErr)
                                    } else if box.videoReader.status == .failed {
                                        let msg = box.videoReader.error?.localizedDescription ?? "读取合成视频帧失败"
                                        pumpState.recordFailure(MediaKitError.writerFailed(msg))
                                    }
                                    videoDone.finished = true
                                    box.videoWriterInput.markAsFinished()
                                    group.leave()
                                }
                            }
                        }
                    }

                    // Audio passthrough pump on independent .utility serial queue
                    if box.audioReaderOutput != nil, box.audioWriterInput != nil, box.audioReader != nil {
                        group.enter()
                        let audioQueue = DispatchQueue(label: "mediakit.danmaku.audio.\(UUID().uuidString)", qos: .utility)
                        let audioDone = TrackDone()

                        box.audioWriterInput?.requestMediaDataWhenReady(on: audioQueue) {
                            guard let aOut = box.audioReaderOutput,
                                  let aIn = box.audioWriterInput,
                                  let aReader = box.audioReader else {
                                if !audioDone.finished {
                                    audioDone.finished = true
                                    group.leave()
                                }
                                return
                            }
                            while aIn.isReadyForMoreMediaData && !audioDone.finished {
                                if Task.isCancelled || session.abortError != nil || pumpState.failureError != nil {
                                    audioDone.finished = true
                                    aIn.markAsFinished()
                                    group.leave()
                                    return
                                }
                                if let sampleBuffer = aOut.copyNextSampleBuffer() {
                                    if !aIn.append(sampleBuffer) {
                                        let err = box.writer.error ?? MediaKitError.writerFailed("写入直通音频样本失败")
                                        pumpState.recordFailure(err)
                                        cancelAll()
                                        audioDone.finished = true
                                        aIn.markAsFinished()
                                        group.leave()
                                        return
                                    }
                                } else {
                                    if aReader.status == .failed, pumpState.failureError == nil {
                                        let msg = aReader.error?.localizedDescription ?? "读取直通音频失败"
                                        pumpState.recordFailure(MediaKitError.unreadableInput(msg))
                                    }
                                    audioDone.finished = true
                                    aIn.markAsFinished()
                                    group.leave()
                                    return
                                }
                            }
                        }
                    }

                    group.notify(queue: DispatchQueue.global(qos: .utility)) {
                        continuation.resume()
                    }
                }

                if Task.isCancelled {
                    throw MediaKitError.cancelled
                }
                if let abortErr = session.abortError {
                    throw abortErr
                }
                if let err = pumpState.failureError {
                    throw err
                }
            } onCancel: {
                cancelAll()
            }

            if videoReader.status == .failed {
                let msg = videoReader.error?.localizedDescription ?? "视频合成读取失败"
                throw MediaKitError.writerFailed(msg)
            }
            if let audioReader, audioReader.status == .failed {
                let msg = audioReader.error?.localizedDescription ?? "音频直通读取失败"
                throw MediaKitError.unreadableInput(msg)
            }
            if pumpState.writtenVideoFrames == 0 {
                let detail = videoReader.error?.localizedDescription ?? "合成器未输出任何视频帧"
                throw MediaKitError.writerFailed(detail)
            }

            await writer.finishWriting()
            guard writer.status == .completed else {
                let msg = writer.error?.localizedDescription ?? "完成弹幕视频写入失败（status=\(writer.status.rawValue)）"
                throw MediaKitError.writerFailed(msg)
            }
        } catch {
            cleanupOnFailure()
            if error is CancellationError {
                throw MediaKitError.cancelled
            }
            throw error
        }
    }

    // MARK: - Transform & HDR Helpers

    /// Converts top-left `AVAssetTrack.preferredTransform` into CoreImage bottom-left coordinate transform
    /// normalized to `renderSize`.
    static func computeCoreImageTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        renderSize: CGSize
    ) -> CGAffineTransform {
        let displayBounds = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        guard displayBounds.width > 0, displayBounds.height > 0 else {
            return .identity
        }
        let normalizedTopLeft = preferredTransform.concatenating(
            CGAffineTransform(translationX: -displayBounds.minX, y: -displayBounds.minY)
        )
        let flipIn = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: naturalSize.height)
        let flipOut = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: displayBounds.height)
        let scale = CGAffineTransform(
            scaleX: renderSize.width / displayBounds.width,
            y: renderSize.height / displayBounds.height
        )
        return flipIn
            .concatenating(normalizedTopLeft)
            .concatenating(flipOut)
            .concatenating(scale)
    }

    private static func isHDRFormat(_ description: CMFormatDescription) -> Bool {
        guard let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] else {
            return false
        }
        if let transfer = extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String {
            if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
                || transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
                return true
            }
        }
        if let primaries = extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String,
           primaries == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String) {
            return true
        }
        if let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] {
            if atoms["dvcC"] != nil || atoms["dvvC"] != nil || atoms["dvwC"] != nil {
                return true
            }
        }
        return false
    }
}

// MARK: - Custom AVMutableVideoComposition Instruction & Compositor

/// Per-render immutable + synchronized state carried via `AVVideoCompositionInstructionProtocol`
/// (zero shared global state across renders).
final class DanmakuRenderSession: @unchecked Sendable {
    let layout: DanmakuLayout
    let renderSize: CGSize
    let colorSpace: CGColorSpace
    let ciContext: CIContext
    let usesMetal: Bool

    private let backgroundPolicy: DanmakuBackgroundPolicy
    private let spriteRenderer: DanmakuSpriteRenderer
    private let stateCondition = NSCondition()
    private var isPausedInBackground = false
    private var storedAbortError: Error?

    init(
        layout: DanmakuLayout,
        renderSize: CGSize,
        metalDevice: MTLDevice?,
        backgroundPolicy: DanmakuBackgroundPolicy
    ) {
        self.layout = layout
        self.renderSize = renderSize
        self.colorSpace = CGColorSpaceCreateDeviceRGB()
        self.backgroundPolicy = backgroundPolicy
        self.spriteRenderer = DanmakuSpriteRenderer(layout: layout, renderSize: renderSize)

        let ciOptions: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .workingColorSpace: self.colorSpace
        ]
        if let metalDevice {
            self.ciContext = CIContext(mtlDevice: metalDevice, options: ciOptions)
            self.usesMetal = true
        } else {
            self.ciContext = CIContext(options: ciOptions)
            self.usesMetal = false
        }
    }

    var abortError: Error? {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return storedAbortError
    }

    func cancel() {
        stateCondition.lock()
        if storedAbortError == nil {
            storedAbortError = MediaKitError.cancelled
        }
        isPausedInBackground = false
        stateCondition.broadcast()
        stateCondition.unlock()
    }

    func handleDidEnterBackground() {
        stateCondition.lock()
        switch backgroundPolicy {
        case .failSafely:
            if storedAbortError == nil {
                storedAbortError = MediaKitError.writerFailed(
                    "应用已进入后台，弹幕烧录已安全暂停；GPU 仅支持前台渲染，请回到前台后重试"
                )
            }
            isPausedInBackground = false
            stateCondition.broadcast()
        case .pauseUntilForeground:
            isPausedInBackground = true
        }
        stateCondition.unlock()
    }

    func handleWillEnterForeground() {
        stateCondition.lock()
        isPausedInBackground = false
        stateCondition.broadcast()
        stateCondition.unlock()
    }

    /// Blocks while paused in background (under `.pauseUntilForeground`) and returns any abort error.
    func waitUntilReadyOrAbort() -> Error? {
        stateCondition.lock()
        defer { stateCondition.unlock() }

        if let err = storedAbortError {
            return err
        }

        if isPausedInBackground {
            switch backgroundPolicy {
            case .failSafely:
                let err = MediaKitError.writerFailed(
                    "应用已进入后台，弹幕烧录已安全暂停；GPU 仅支持前台渲染，请回到前台后重试"
                )
                storedAbortError = err
                return err
            case .pauseUntilForeground(let timeoutSeconds):
                let deadline = Date(timeIntervalSinceNow: max(0.05, timeoutSeconds))
                while isPausedInBackground && storedAbortError == nil {
                    if !stateCondition.wait(until: deadline) {
                        let err = MediaKitError.writerFailed(
                            "应用停留在后台超过等待时间，弹幕烧录已安全暂停，请回到前台后重试"
                        )
                        storedAbortError = err
                        isPausedInBackground = false
                        return err
                    }
                }
            }
        }
        return storedAbortError
    }

    /// Renders active danmaku sprites onto `baseImage` at `compositionTimeSeconds`.
    /// Must be called on the compositor's serial render queue.
    func composite(over baseImage: CIImage, atTime timeSeconds: Double, bounds: CGRect) -> CIImage {
        spriteRenderer.composite(over: baseImage, atTime: timeSeconds, bounds: bounds)
    }
}

final class DanmakuVideoCompositionInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing: Bool = false
    let containsTweening: Bool = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    let sourceTrackID: CMPersistentTrackID
    let sourceTransform: CGAffineTransform
    let session: DanmakuRenderSession

    init(
        timeRange: CMTimeRange,
        sourceTrackID: CMPersistentTrackID,
        sourceTransform: CGAffineTransform,
        session: DanmakuRenderSession
    ) {
        self.timeRange = timeRange
        self.sourceTrackID = sourceTrackID
        self.requiredSourceTrackIDs = [NSNumber(value: sourceTrackID)]
        self.sourceTransform = sourceTransform
        self.session = session
        super.init()
    }
}

/// Custom `AVVideoCompositing` compositor backed by Metal / CoreImage.
final class DanmakuVideoCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let renderQueue = DispatchQueue(label: "mediakit.danmaku.compositor", qos: .utility)
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var renderContext: AVVideoCompositionRenderContext?
        var cancelled = false
    }

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        lock.withLock { $0.renderContext = newRenderContext }
    }

    func cancelAllPendingVideoCompositionRequests() {
        // Cancel only requests already queued on `renderQueue`, then reset the flag so
        // subsequent requests after AVFoundation's initial startup flush proceed normally.
        lock.withLock { $0.cancelled = true }
        renderQueue.sync { [weak self] in
            self?.lock.withLock { $0.cancelled = false }
        }
    }

    func startRequest(_ asyncVideoCompositionRequest: AVAsynchronousVideoCompositionRequest) {
        renderQueue.async { [weak self] in
            guard let self else {
                asyncVideoCompositionRequest.finishCancelledRequest()
                return
            }

            let state = self.lock.withLock { $0 }
            if state.cancelled {
                asyncVideoCompositionRequest.finishCancelledRequest()
                return
            }

            guard let instruction = asyncVideoCompositionRequest.videoCompositionInstruction
                as? DanmakuVideoCompositionInstruction else {
                asyncVideoCompositionRequest.finish(with: MediaKitError.writerFailed("缺少弹幕合成指令"))
                return
            }

            let session = instruction.session
            if let abortErr = session.waitUntilReadyOrAbort() {
                if let mediaErr = abortErr as? MediaKitError, mediaErr == .cancelled {
                    asyncVideoCompositionRequest.finishCancelledRequest()
                } else {
                    asyncVideoCompositionRequest.finish(with: abortErr)
                }
                return
            }

            guard let renderContext = state.renderContext,
                  let outputPixelBuffer = renderContext.newPixelBuffer() else {
                asyncVideoCompositionRequest.finish(with: MediaKitError.writerFailed("无法分配弹幕输出像素缓冲区"))
                return
            }

            guard let sourcePixelBuffer = asyncVideoCompositionRequest.sourceFrame(
                byTrackID: instruction.sourceTrackID
            ) else {
                asyncVideoCompositionRequest.finish(with: MediaKitError.unreadableInput("无法获取源视频解码帧"))
                return
            }

            autoreleasepool {
                let bounds = CGRect(origin: .zero, size: session.renderSize)
                var baseImage = CIImage(cvPixelBuffer: sourcePixelBuffer)
                if !instruction.sourceTransform.isIdentity {
                    baseImage = baseImage.transformed(by: instruction.sourceTransform)
                }
                baseImage = baseImage.cropped(to: bounds)

                let timeSeconds = asyncVideoCompositionRequest.compositionTime.seconds
                let composed = session.composite(
                    over: baseImage,
                    atTime: timeSeconds.isFinite ? max(0, timeSeconds) : 0,
                    bounds: bounds
                )
                session.ciContext.render(
                    composed,
                    to: outputPixelBuffer,
                    bounds: bounds,
                    colorSpace: session.colorSpace
                )
            }

            asyncVideoCompositionRequest.finish(withComposedVideoFrame: outputPixelBuffer)
        }
    }
}

// MARK: - Sprite Rasterizer & Compositor (CoreText + CoreImage / Metal)

/// Caches per-comment rasterized sprites and composites active danmaku matching `app/danmaku.py` geometry.
public final class DanmakuSpriteRenderer {
    private struct Sprite {
        let cgImage: CGImage
        let ciImage: CIImage
        let width: CGFloat
        let height: CGFloat
    }

    private let layout: DanmakuLayout
    private let renderSize: CGSize
    private let scaleX: CGFloat
    private let scaleY: CGFloat
    private let fontScale: CGFloat
    private let outlineWidth: CGFloat
    private let padding: CGFloat
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private var nextIndex: Int = 0
    private var lastTime: Double = -1.0
    private var activeIndices: [Int] = []
    private var sprites: [Int: Sprite] = [:]

    /// Threshold above which sprites are batched into a single transparent overlay image
    /// to avoid deep CoreImage DAG compilation overhead during dense danmaku barrages.
    private static let directCompositeThreshold = 24

    public init(layout: DanmakuLayout, renderSize: CGSize) {
        self.layout = layout
        self.renderSize = renderSize
        self.scaleX = renderSize.width / CGFloat(layout.canvasWidth)
        self.scaleY = renderSize.height / CGFloat(layout.canvasHeight)
        self.fontScale = min(scaleX, scaleY)
        // Matches app/danmaku.py ASS Outline=1.6 and DanmakuBurner.kt outline = 1.6 * scale
        self.outlineWidth = max(0.8, 1.6 * fontScale)
        self.padding = ceil(outlineWidth * 2.0) + 1.0
    }

    func composite(over baseImage: CIImage, atTime t: Double, bounds: CGRect) -> CIImage {
        if t < lastTime {
            nextIndex = 0
            activeIndices.removeAll(keepingCapacity: true)
            sprites.removeAll(keepingCapacity: true)
        }
        lastTime = t

        let items = layout.items
        while nextIndex < items.count && items[nextIndex].startTime <= t {
            activeIndices.append(nextIndex)
            nextIndex += 1
        }

        if !activeIndices.isEmpty {
            activeIndices.removeAll { idx in
                if t >= items[idx].endTime(in: layout) {
                    sprites.removeValue(forKey: idx)
                    return true
                }
                return false
            }
        }

        guard !activeIndices.isEmpty else {
            return baseImage
        }

        let placements = computeVisiblePlacements(atTime: t)
        guard !placements.isEmpty else {
            return baseImage
        }

        if placements.count <= Self.directCompositeThreshold {
            var current = baseImage
            for (sprite, rectBL) in placements {
                let positioned = sprite.ciImage.transformed(
                    by: CGAffineTransform(translationX: rectBL.origin.x, y: rectBL.origin.y)
                )
                current = positioned.composited(over: current)
            }
            return current.cropped(to: bounds)
        }

        // Dense barrage batch path: blit cached CGImage sprites into one overlay image, then 1 Metal pass.
        if let overlayImage = renderBatchedOverlay(placements: placements) {
            return overlayImage.composited(over: baseImage).cropped(to: bounds)
        }
        return baseImage
    }

    /// Rasterization is uncached so live playback can retire images as they leave the window.
    public func image(for item: DanmakuItem) -> CGImage? {
        rasterizeSprite(for: item)?.cgImage
    }

    public func origin(for item: DanmakuItem, progress: CGFloat, sprite: CGImage) -> CGPoint {
        let cw = CGFloat(layout.canvasWidth)
        let ch = CGFloat(layout.canvasHeight)
        let rowH = CGFloat(layout.rowHeight)
        let outW = renderSize.width
        let estW = CGFloat(item.estimatedWidth)
        let row = CGFloat(item.row)

        let x: CGFloat
        let yTop: CGFloat
        switch item.kind {
        case .scroll:
            x = (cw + (-estW - cw) * progress) * scaleX - padding
            yTop = row * rowH * scaleY - padding
        case .reverseScroll:
            x = (-estW + (cw + estW) * progress) * scaleX - padding
            yTop = row * rowH * scaleY - padding
        case .top:
            x = (outW - CGFloat(sprite.width)) * 0.5
            yTop = row * rowH * scaleY - padding
        case .bottom:
            x = (outW - CGFloat(sprite.width)) * 0.5
            yTop = (ch - row * rowH) * scaleY - CGFloat(sprite.height) + padding
        }

        return CGPoint(x: x, y: yTop)
    }

    private func computeVisiblePlacements(atTime t: Double) -> [(Sprite, CGRect)] {
        let outW = renderSize.width
        let outH = renderSize.height

        var visible: [(Sprite, CGRect)] = []
        visible.reserveCapacity(activeIndices.count)

        for idx in activeIndices {
            let item = layout.items[idx]
            let duration = item.duration(in: layout)
            guard duration > 0 else { continue }
            let progress = CGFloat((t - item.startTime) / duration)
            guard progress >= 0 && progress < 1.0 else { continue }

            guard let sprite = cachedSprite(forIndex: idx) else { continue }
            let point = origin(for: item, progress: progress, sprite: sprite.cgImage)
            let x = point.x
            let yTop = point.y

            // Convert top-left (y down) coordinates to CoreImage bottom-left (y up).
            let yBottomLeft = outH - yTop - sprite.height

            if x > outW || x + sprite.width < 0 || yBottomLeft > outH || yBottomLeft + sprite.height < 0 {
                continue
            }

            visible.append((sprite, CGRect(x: x, y: yBottomLeft, width: sprite.width, height: sprite.height)))
        }
        return visible
    }

    private func renderBatchedOverlay(placements: [(Sprite, CGRect)]) -> CIImage? {
        let width = max(1, Int(renderSize.width.rounded()))
        let height = max(1, Int(renderSize.height.rounded()))
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.interpolationQuality = .low
        for (sprite, rectBL) in placements {
            ctx.draw(sprite.cgImage, in: rectBL)
        }
        guard let cgImage = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }

    private func cachedSprite(forIndex idx: Int) -> Sprite? {
        if let existing = sprites[idx] {
            return existing
        }
        guard let created = rasterizeSprite(for: layout.items[idx]) else {
            return nil
        }
        sprites[idx] = created
        return created
    }

    private func rasterizeSprite(for item: DanmakuItem) -> Sprite? {
        let fontSize = max(8.0, CGFloat(item.fontSize) * fontScale)
        let font = makeDanmakuFont(size: fontSize)

        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorFromContextAttributeName: kCFBooleanTrue as Any
        ]
        guard let attributed = CFAttributedStringCreate(
            kCFAllocatorDefault,
            item.text as CFString,
            attributes as CFDictionary
        ) else {
            return nil
        }

        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let typographicWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        guard typographicWidth > 0 else { return nil }

        let width = max(1, Int(ceil(typographicWidth + padding * 2.0)))
        let height = max(1, Int(ceil(ascent + descent + padding * 2.0)))

        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)

        // Apply uniform opacity over stroke+fill combined so black outline never bleeds through fill.
        ctx.setAlpha(CGFloat(layout.opacity))
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)

        let baselineY = padding + descent
        ctx.textMatrix = .identity

        // 1. Black outer stroke
        ctx.setLineWidth(outlineWidth * 2.0)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.setTextDrawingMode(.stroke)
        ctx.textPosition = CGPoint(x: padding, y: baselineY)
        CTLineDraw(line, ctx)

        // 2. Colored foreground fill
        ctx.setFillColor(
            red: item.redComponent,
            green: item.greenComponent,
            blue: item.blueComponent,
            alpha: 1
        )
        ctx.setTextDrawingMode(.fill)
        ctx.textPosition = CGPoint(x: padding, y: baselineY)
        CTLineDraw(line, ctx)

        ctx.endTransparencyLayer()

        guard let cgImage = ctx.makeImage() else { return nil }
        return Sprite(
            cgImage: cgImage,
            ciImage: CIImage(cgImage: cgImage),
            width: CGFloat(width),
            height: CGFloat(height)
        )
    }

    private func makeDanmakuFont(size: CGFloat) -> CTFont {
        // Prefer PingFang SC Semibold (matches app/danmaku.py on Apple platforms), fallback to bold system font.
        let preferredName = "PingFangSC-Semibold" as CFString
        let descriptor = CTFontDescriptorCreateWithNameAndSize(preferredName, size)
        if let matched = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, nil) {
            return CTFontCreateWithFontDescriptor(matched, size, nil)
        }
        return CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
    }
}
