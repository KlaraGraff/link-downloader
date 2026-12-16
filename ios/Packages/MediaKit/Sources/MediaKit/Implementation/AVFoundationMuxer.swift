@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import os

/// Native AVFoundation passthrough muxer (`outputSettings: nil`, zero re-encoding).
///
/// Video and audio tracks are fed concurrently on independent `.utility` serial queues to prevent
/// `AVAssetWriter` interleaving deadlocks. Supports live progress reporting, cooperative task
/// cancellation with partial file cleanup, fMP4 remuxing, media inspection, and Dolby Vision
/// `dvcC` preservation.
public struct AVFoundationMuxer: Muxer, Sendable {
    public static let dolbyVisionFallbackNote = "杜比视界标记没写进去，已存成普通 HDR"
    private static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "AVFoundationMuxer")

    typealias DolbyVisionRestorer = @Sendable (DolbyVisionConfiguration, URL) throws -> Void
    typealias DolbyVisionDetector = @Sendable (URL) -> Bool
    typealias SampleAppender = @Sendable (AVMediaType, AVAssetWriterInput, CMSampleBuffer) -> Bool

    private let restoreDolbyVision: DolbyVisionRestorer
    private let hasDolbyVisionBox: DolbyVisionDetector
    private let appendSample: SampleAppender
    private let onNote: (@Sendable (String) -> Void)?
    private let onSampleCopied: (@Sendable (AVMediaType) -> Void)?

    public init(onNote: (@Sendable (String) -> Void)? = nil) {
        self.restoreDolbyVision = { try DolbyVisionPatcher.restore($0, into: $1) }
        self.hasDolbyVisionBox = { DolbyVisionPatcher.hasDolbyVisionBox(in: $0) }
        self.appendSample = { _, input, sample in input.append(sample) }
        self.onNote = onNote
        self.onSampleCopied = nil
    }

    internal init(
        restoreDolbyVision: @escaping DolbyVisionRestorer = { try DolbyVisionPatcher.restore($0, into: $1) },
        hasDolbyVisionBox: @escaping DolbyVisionDetector = { DolbyVisionPatcher.hasDolbyVisionBox(in: $0) },
        appendSample: @escaping SampleAppender = { _, input, sample in input.append(sample) },
        onNote: (@Sendable (String) -> Void)? = nil,
        onSampleCopied: (@Sendable (AVMediaType) -> Void)? = nil
    ) {
        self.restoreDolbyVision = restoreDolbyVision
        self.hasDolbyVisionBox = hasDolbyVisionBox
        self.appendSample = appendSample
        self.onNote = onNote
        self.onSampleCopied = onSampleCopied
    }

    public func merge(
        _ request: MuxRequest,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await runUtilityTask {
            try Task.checkCancellationOrThrowMediaCancelled()

            guard FileManager.default.fileExists(atPath: request.videoURL.path) else {
                throw MediaKitError.unreadableInput("视频文件不存在：\(request.videoURL.lastPathComponent)")
            }
            guard FileManager.default.fileExists(atPath: request.audioURL.path) else {
                throw MediaKitError.unreadableInput("音频文件不存在：\(request.audioURL.lastPathComponent)")
            }

            let videoAsset = AVURLAsset(url: request.videoURL)
            let audioAsset = AVURLAsset(url: request.audioURL)

            guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else {
                throw MediaKitError.missingTrack("video")
            }
            guard let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first else {
                throw MediaKitError.missingTrack("audio")
            }

            let sourceDV = request.preserveDolbyVision ? DolbyVisionPatcher.find(in: request.videoURL) : nil

            let videoDuration = (try? await videoAsset.load(.duration).seconds) ?? 0
            let audioDuration = (try? await audioAsset.load(.duration).seconds) ?? 0
            let expectedDuration = max(
                videoDuration.isFinite ? videoDuration : 0,
                audioDuration.isFinite ? audioDuration : 0
            )

            let specs = [
                PassthroughTrackSpec(asset: videoAsset, track: videoTrack, mediaType: .video, drivesProgress: true),
                PassthroughTrackSpec(asset: audioAsset, track: audioTrack, mediaType: .audio, drivesProgress: false)
            ]

            try await passthroughWrite(
                tracks: specs,
                outputURL: request.outputURL,
                fileType: .mp4,
                expectedDuration: expectedDuration,
                isRemux: false,
                onProgress: onProgress
            )

            if let dv = sourceDV, !hasDolbyVisionBox(request.outputURL) {
                do {
                    try restoreDolbyVision(dv, request.outputURL)
                } catch {
                    Self.logger.warning("Dolby Vision restore degraded to standard HDR: \(error.localizedDescription, privacy: .public)")
                    onNote?(Self.dolbyVisionFallbackNote)
                }
            }

            onProgress(1.0)
            return request.outputURL
        }
    }

    public func remuxFragmentedMP4(
        inputURL: URL,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await runUtilityTask {
            try Task.checkCancellationOrThrowMediaCancelled()

            guard FileManager.default.fileExists(atPath: inputURL.path) else {
                throw MediaKitError.unreadableInput("输入文件不存在：\(inputURL.lastPathComponent)")
            }

            let asset = AVURLAsset(url: inputURL)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)

            var specs: [PassthroughTrackSpec] = []
            if let videoTrack = videoTracks.first {
                specs.append(PassthroughTrackSpec(asset: asset, track: videoTrack, mediaType: .video, drivesProgress: true))
            }
            if let audioTrack = audioTracks.first {
                specs.append(PassthroughTrackSpec(
                    asset: asset,
                    track: audioTrack,
                    mediaType: .audio,
                    drivesProgress: videoTracks.isEmpty
                ))
            }
            guard !specs.isEmpty else {
                throw MediaKitError.missingTrack("video/audio")
            }

            let sourceDV = DolbyVisionPatcher.find(in: inputURL)
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            let expectedDuration = duration.isFinite ? max(0, duration) : 0

            let fileType: AVFileType = (videoTracks.isEmpty && outputURL.pathExtension.lowercased() == "m4a")
                ? .m4a
                : .mp4

            try await passthroughWrite(
                tracks: specs,
                outputURL: outputURL,
                fileType: fileType,
                expectedDuration: expectedDuration,
                isRemux: true,
                onProgress: onProgress
            )

            if let dv = sourceDV, !hasDolbyVisionBox(outputURL) {
                do {
                    try restoreDolbyVision(dv, outputURL)
                } catch {
                    Self.logger.warning("Dolby Vision restore degraded to standard HDR: \(error.localizedDescription, privacy: .public)")
                    onNote?(Self.dolbyVisionFallbackNote)
                }
            }

            onProgress(1.0)
            return outputURL
        }
    }

    public func inspectMedia(at url: URL) async throws -> MediaFileInfo {
        try await runUtilityTask {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw MediaKitError.unreadableInput("文件不存在：\(url.lastPathComponent)")
            }

            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let fileSizeBytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0

            let asset = AVURLAsset(url: url)
            let isPlayable = (try? await asset.load(.isPlayable)) ?? false
            let durationCM = (try? await asset.load(.duration)) ?? .zero
            let durationSeconds = (durationCM.isNumeric && durationCM.seconds.isFinite)
                ? max(0, durationCM.seconds)
                : 0
            let tracks = (try? await asset.load(.tracks)) ?? []

            var width = 0
            var height = 0
            var frameRate: Double = 0
            var videoFourCC = ""
            var audioFourCC = ""
            var totalBitrate: Double = 0
            var isHDR = false
            var hasDVCC = DolbyVisionPatcher.hasDolbyVisionBox(in: url)

            if let videoTrack = tracks.first(where: { $0.mediaType == .video }) {
                let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
                let transform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
                let transformed = naturalSize.applying(transform)
                width = Int(abs(transformed.width).rounded())
                height = Int(abs(transformed.height).rounded())

                let nominalFPS = (try? await videoTrack.load(.nominalFrameRate)) ?? 0
                frameRate = Double(nominalFPS)

                let videoRate = (try? await videoTrack.load(.estimatedDataRate)) ?? 0
                if videoRate.isFinite && videoRate > 0 {
                    totalBitrate += Double(videoRate)
                }

                let characteristics = (try? await videoTrack.load(.mediaCharacteristics)) ?? []
                if characteristics.contains(.containsHDRVideo) {
                    isHDR = true
                }

                if let formatDesc = (try? await videoTrack.load(.formatDescriptions))?.first {
                    let subType = CMFormatDescriptionGetMediaSubType(formatDesc)
                    videoFourCC = Self.fourCCString(from: subType)
                    if ["dvh1", "dvhe", "dav1"].contains(videoFourCC) {
                        hasDVCC = true
                        isHDR = true
                    }
                    let (descHDR, descDVCC) = Self.inspectVideoFormatExtensions(formatDesc)
                    if descHDR { isHDR = true }
                    if descDVCC {
                        hasDVCC = true
                        isHDR = true
                    }
                }
            }

            if let audioTrack = tracks.first(where: { $0.mediaType == .audio }) {
                let audioRate = (try? await audioTrack.load(.estimatedDataRate)) ?? 0
                if audioRate.isFinite && audioRate > 0 {
                    totalBitrate += Double(audioRate)
                }
                if let formatDesc = (try? await audioTrack.load(.formatDescriptions))?.first {
                    let subType = CMFormatDescriptionGetMediaSubType(formatDesc)
                    audioFourCC = Self.fourCCString(from: subType)
                }
            }

            if hasDVCC {
                isHDR = true
            }

            let bitrateBitsPerSecond: Int64
            if totalBitrate > 0 {
                bitrateBitsPerSecond = Int64(totalBitrate.rounded())
            } else if durationSeconds > 0 && fileSizeBytes > 0 {
                bitrateBitsPerSecond = Int64((Double(fileSizeBytes) * 8.0 / durationSeconds).rounded())
            } else {
                bitrateBitsPerSecond = 0
            }

            return MediaFileInfo(
                width: width,
                height: height,
                frameRate: frameRate,
                durationSeconds: durationSeconds,
                videoCodecFourCC: videoFourCC,
                audioCodecFourCC: audioFourCC,
                bitrateBitsPerSecond: bitrateBitsPerSecond,
                isHDR: isHDR,
                hasDolbyVisionDVCC: hasDVCC,
                isPlayable: isPlayable,
                fileSizeBytes: fileSizeBytes
            )
        }
    }

    public func isMPEGTS(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 564), data.count >= 377 else {
            return false
        }
        return data[0] == 0x47 && data[188] == 0x47 && data[376] == 0x47
    }

    // MARK: - Internal Passthrough Engine

    private struct PassthroughTrackSpec {
        let asset: AVAsset
        let track: AVAssetTrack
        let mediaType: AVMediaType
        let drivesProgress: Bool
    }

    private struct TrackPipeline: @unchecked Sendable {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let input: AVAssetWriterInput
        let queue: DispatchQueue
        let mediaType: AVMediaType
        let drivesProgress: Bool
    }

    private final class MuxPumpState: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: State())

        private struct State {
            var isCancelled = false
            var firstError: Error?
            var lastProgress: Double = -1
            var lastReportTime: CFAbsoluteTime = 0
        }

        var isCancelled: Bool {
            lock.withLock { $0.isCancelled }
        }

        var firstError: Error? {
            lock.withLock { $0.firstError }
        }

        func markCancelled() {
            lock.withLock { $0.isCancelled = true }
        }

        func recordError(_ error: Error) {
            lock.withLock { state in
                if state.firstError == nil {
                    state.firstError = error
                }
            }
        }

        func shouldReportProgress(_ value: Double, now: CFAbsoluteTime) -> Bool {
            lock.withLock { state in
                if state.lastProgress < 0 {
                    state.lastProgress = value
                    state.lastReportTime = now
                    return true
                }
                if (now - state.lastReportTime) >= 0.25 && (value - state.lastProgress) >= 0.005 {
                    state.lastProgress = value
                    state.lastReportTime = now
                    return true
                }
                return false
            }
        }
    }

    private func passthroughWrite(
        tracks: [PassthroughTrackSpec],
        outputURL: URL,
        fileType: AVFileType,
        expectedDuration: Double,
        isRemux: Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellationOrThrowMediaCancelled()

        let fm = FileManager.default
        let parentDir = outputURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: fileType)
        } catch {
            throw isRemux
                ? MediaKitError.remuxFailed(error.localizedDescription)
                : MediaKitError.writerFailed(error.localizedDescription)
        }

        var pipelines: [TrackPipeline] = []
        let cleanupOnFailure = {
            for p in pipelines {
                if p.reader.status == .reading {
                    p.reader.cancelReading()
                }
            }
            if writer.status == .writing {
                writer.cancelWriting()
            }
            try? FileManager.default.removeItem(at: outputURL)
        }

        do {
            for (index, spec) in tracks.enumerated() {
                try Task.checkCancellationOrThrowMediaCancelled()

                let reader = try AVAssetReader(asset: spec.asset)
                let output = AVAssetReaderTrackOutput(track: spec.track, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw MediaKitError.unreadableInput("无法读取 \(spec.mediaType.rawValue) 轨道")
                }
                reader.add(output)

                let formatHint = try await spec.track.load(.formatDescriptions).first
                let input = AVAssetWriterInput(mediaType: spec.mediaType, outputSettings: nil, sourceFormatHint: formatHint)
                input.expectsMediaDataInRealTime = false
                if spec.mediaType == .video {
                    input.transform = (try? await spec.track.load(.preferredTransform)) ?? .identity
                }

                guard writer.canAdd(input) else {
                    throw MediaKitError.unsupportedFormat("AVAssetWriter 不支持添加 \(spec.mediaType.rawValue) 轨道")
                }
                writer.add(input)

                let queue = DispatchQueue(
                    label: "com.linkdownloader.mediakit.muxer.\(spec.mediaType.rawValue).\(index).\(UUID().uuidString)",
                    qos: .utility
                )
                pipelines.append(TrackPipeline(
                    reader: reader,
                    output: output,
                    input: input,
                    queue: queue,
                    mediaType: spec.mediaType,
                    drivesProgress: spec.drivesProgress
                ))
            }

            guard writer.startWriting() else {
                let message = writer.error?.localizedDescription ?? "AVAssetWriter 启动失败"
                throw isRemux ? MediaKitError.remuxFailed(message) : MediaKitError.writerFailed(message)
            }
            writer.startSession(atSourceTime: .zero)

            for pipeline in pipelines {
                guard pipeline.reader.startReading() else {
                    let message = pipeline.reader.error?.localizedDescription ?? "AVAssetReader 启动失败"
                    throw MediaKitError.unreadableInput(message)
                }
            }

            let state = MuxPumpState()
            let group = DispatchGroup()

            final class TrackCompletionBox: @unchecked Sendable {
                var finished = false
            }

            struct ScheduledTrack: @unchecked Sendable {
                let pipeline: TrackPipeline
                let box: TrackCompletionBox
                let finishOnTrackQueue: @Sendable () -> Void
            }

            var scheduledTracks: [ScheduledTrack] = []
            scheduledTracks.reserveCapacity(pipelines.count)
            var finishClosures: [@Sendable () -> Void] = []
            finishClosures.reserveCapacity(pipelines.count)

            for pipeline in pipelines {
                group.enter()
                let box = TrackCompletionBox()
                let finishOnTrackQueue: @Sendable () -> Void = {
                    guard !box.finished else { return }
                    box.finished = true
                    if state.isCancelled || state.firstError != nil {
                        pipeline.reader.cancelReading()
                    }
                    pipeline.input.markAsFinished()
                    group.leave()
                }
                finishClosures.append {
                    pipeline.queue.async(execute: finishOnTrackQueue)
                }
                scheduledTracks.append(ScheduledTrack(
                    pipeline: pipeline,
                    box: box,
                    finishOnTrackQueue: finishOnTrackQueue
                ))
            }

            let cancelHooks = finishClosures
            let abortAllTracks: @Sendable () -> Void = {
                for hook in cancelHooks {
                    hook()
                }
            }

            for track in scheduledTracks {
                let pipeline = track.pipeline
                let box = track.box
                let finishOnTrackQueue = track.finishOnTrackQueue

                pipeline.input.requestMediaDataWhenReady(on: pipeline.queue) {
                    while pipeline.input.isReadyForMoreMediaData && !box.finished {
                        let shouldStop: Bool = autoreleasepool {
                            if state.isCancelled || state.firstError != nil {
                                finishOnTrackQueue()
                                return true
                            }
                            if let sample = pipeline.output.copyNextSampleBuffer() {
                                onSampleCopied?(pipeline.mediaType)
                                if pipeline.drivesProgress && expectedDuration > 0 {
                                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                                    if pts.isValid && pts.isNumeric {
                                        let fraction = min(0.99, max(0.0, pts.seconds / expectedDuration))
                                        let now = CFAbsoluteTimeGetCurrent()
                                        if state.shouldReportProgress(fraction, now: now) {
                                            onProgress(fraction)
                                        }
                                    }
                                }
                                if !appendSample(pipeline.mediaType, pipeline.input, sample) {
                                    state.recordError(MediaKitError.writerFailed("写入样本失败"))
                                    finishOnTrackQueue()
                                    abortAllTracks()
                                    return true
                                }
                                return false
                            } else {
                                if pipeline.reader.status == .failed {
                                    let err = pipeline.reader.error ?? MediaKitError.unreadableInput("读取媒体样本失败")
                                    state.recordError(err)
                                    finishOnTrackQueue()
                                    abortAllTracks()
                                    return true
                                }
                                finishOnTrackQueue()
                                return true
                            }
                        }
                        if shouldStop { return }
                    }
                }
            }

            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    group.notify(queue: DispatchQueue.global(qos: .utility)) {
                        continuation.resume()
                    }
                }
            } onCancel: {
                state.markCancelled()
                abortAllTracks()
            }

            if state.isCancelled || Task.isCancelled {
                throw MediaKitError.cancelled
            }

            if let error = state.firstError {
                if let writerError = writer.error {
                    throw isRemux
                        ? MediaKitError.remuxFailed(writerError.localizedDescription)
                        : MediaKitError.writerFailed(writerError.localizedDescription)
                }
                if let mkError = error as? MediaKitError {
                    throw mkError
                }
                throw isRemux
                    ? MediaKitError.remuxFailed(error.localizedDescription)
                    : MediaKitError.writerFailed(error.localizedDescription)
            }

            for pipeline in pipelines where pipeline.reader.status == .failed {
                let message = pipeline.reader.error?.localizedDescription ?? "读取媒体轨道失败"
                throw isRemux ? MediaKitError.remuxFailed(message) : MediaKitError.unreadableInput(message)
            }

            await writer.finishWriting()
            if writer.status != .completed {
                let message = writer.error?.localizedDescription ?? "完成写入失败（status=\(writer.status.rawValue)）"
                throw isRemux ? MediaKitError.remuxFailed(message) : MediaKitError.writerFailed(message)
            }
        } catch {
            cleanupOnFailure()
            if error is CancellationError {
                throw MediaKitError.cancelled
            }
            throw error
        }
    }

    // MARK: - Helpers

    private static func fourCCString(from code: FourCharCode) -> String {
        let chars: [Character] = [24, 16, 8, 0].map { shift in
            Character(UnicodeScalar(UInt8((code >> shift) & 0xFF)))
        }
        return String(chars).trimmingCharacters(in: .whitespaces)
    }

    private static func inspectVideoFormatExtensions(_ description: CMFormatDescription) -> (isHDR: Bool, hasDVCC: Bool) {
        guard let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] else {
            return (false, false)
        }

        var isHDR = false
        var hasDVCC = false

        if let transfer = extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String {
            if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
                || transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
                isHDR = true
            }
        }

        if let primaries = extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String,
           primaries == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String) {
            isHDR = true
        }

        if let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] {
            if atoms["dvcC"] != nil || atoms["dvvC"] != nil || atoms["dvwC"] != nil {
                hasDVCC = true
                isHDR = true
            }
        }

        return (isHDR, hasDVCC)
    }
}

// MARK: - Internal Utility Concurrency Helpers

/// Executes media work on a `.utility` priority detached task while propagating structured cancellation.
func runUtilityTask<T: Sendable>(
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let task = Task.detached(priority: .utility) {
        try await operation()
    }
    return try await withTaskCancellationHandler {
        try await task.value
    } onCancel: {
        task.cancel()
    }
}

extension Task where Success == Never, Failure == Never {
    static func checkCancellationOrThrowMediaCancelled() throws {
        if Task.isCancelled {
            throw MediaKitError.cancelled
        }
    }
}
