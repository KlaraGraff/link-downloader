@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import os
import UniformTypeIdentifiers

/// Passthrough clip reader supporting both local `timeRange` trimming and on-demand remote
/// byte-range clipping via custom `ldclip://` `AVAssetResourceLoaderDelegate` backed by `ClipByteSource`.
public struct AVAssetClipReader: ClipReader, Sendable {
    public static let customScheme = "ldclip"

    public init() {}

    public func exportClip(from sourceURL: URL, range: ClipRange, outputURL: URL) async throws -> URL {
        try await runUtilityTask {
            try Task.checkCancellationOrThrowMediaCancelled()
            try Self.validateRange(range)

            guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                throw MediaKitError.unreadableInput("源媒体文件不存在：\(sourceURL.lastPathComponent)")
            }

            let asset = AVURLAsset(url: sourceURL)
            try await exportAssetTracks(
                sources: [ClipTrackAssetSource(asset: asset, allowedTypes: [.video, .audio])],
                range: range,
                outputURL: outputURL,
                onProgress: { _ in }
            )
            return outputURL
        }
    }

    public func exportRemoteClip(
        _ request: RemoteClipRequest,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await runUtilityTask {
            let videoSource = request.videoSource
            let audioSource = request.audioSource

            var delegates: [ClipResourceLoaderDelegate] = []
            func cleanupSources() async {
                for delegate in delegates {
                    delegate.cancelAll()
                }
                await videoSource.close()
                if let audioSource {
                    await audioSource.close()
                }
            }

            do {
                try Task.checkCancellationOrThrowMediaCancelled()
                try Self.validateRange(request.range)

                guard videoSource.totalBytes > 0 else {
                    throw MediaKitError.unreadableInput("远程视频流字节数为 0")
                }

                let (videoAsset, videoDelegate) = Self.makeRemoteAsset(for: videoSource, label: "video")
                delegates.append(videoDelegate)

                var assetSources: [ClipTrackAssetSource] = []
                if let audioSource {
                    guard audioSource.totalBytes > 0 else {
                        throw MediaKitError.unreadableInput("远程音频流字节数为 0")
                    }
                    let (audioAsset, audioDelegate) = Self.makeRemoteAsset(for: audioSource, label: "audio")
                    delegates.append(audioDelegate)
                    assetSources.append(ClipTrackAssetSource(asset: videoAsset, allowedTypes: [.video]))
                    assetSources.append(ClipTrackAssetSource(asset: audioAsset, allowedTypes: [.audio]))
                } else {
                    assetSources.append(ClipTrackAssetSource(asset: videoAsset, allowedTypes: [.video, .audio]))
                }

                onProgress(0.05)

                try await exportAssetTracks(
                    sources: assetSources,
                    range: request.range,
                    outputURL: request.outputURL,
                    onProgress: { fraction in
                        onProgress(0.05 + fraction * 0.95)
                    }
                )
                _ = delegates.count

                await cleanupSources()
                onProgress(1.0)
                return request.outputURL
            } catch {
                await cleanupSources()
                if error is CancellationError {
                    throw MediaKitError.cancelled
                }
                throw error
            }
        }
    }

    // MARK: - Shared Passthrough Clip Engine

    private struct ClipTrackAssetSource {
        let asset: AVURLAsset
        let allowedTypes: [AVMediaType]
    }

    private struct SelectedTrack {
        let asset: AVURLAsset
        let track: AVAssetTrack
        let mediaType: AVMediaType
        let drivesProgress: Bool
    }

    private static func validateRange(_ range: ClipRange) throws {
        guard range.startSeconds.isFinite,
              range.endSeconds.isFinite,
              range.startSeconds >= 0,
              range.durationSeconds > 0 else {
            throw MediaKitError.unreadableInput("无效的裁剪时间范围（\(range.startSeconds)s - \(range.endSeconds)s）")
        }
    }

    private static func makeRemoteAsset(
        for source: any ClipByteSource,
        label: String
    ) -> (AVURLAsset, ClipResourceLoaderDelegate) {
        let ext = preferredFileExtension(forUTI: source.contentTypeUTI)
        let url = URL(string: "\(customScheme)://stream/\(label)-\(UUID().uuidString).\(ext)")!
        let asset = AVURLAsset(url: url)
        let queue = DispatchQueue(
            label: "com.linkdownloader.mediakit.clip.loader.\(label).\(UUID().uuidString)",
            qos: .utility
        )
        let delegate = ClipResourceLoaderDelegate(source: source, queue: queue)
        asset.resourceLoader.setDelegate(delegate, queue: queue)
        return (asset, delegate)
    }

    private static func preferredFileExtension(forUTI uti: String) -> String {
        if let type = UTType(uti), let ext = type.preferredFilenameExtension {
            return ext
        }
        if uti.contains("mpeg-4-audio") || uti.contains("m4a") {
            return "m4a"
        }
        return "mp4"
    }

    private func exportAssetTracks(
        sources: [ClipTrackAssetSource],
        range: ClipRange,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellationOrThrowMediaCancelled()

        var selected: [SelectedTrack] = []
        var maxDuration: Double = 0
        var hasVideo = false

        for source in sources {
            let durationCM = try await source.asset.load(.duration)
            if durationCM.isNumeric && durationCM.seconds.isFinite {
                maxDuration = max(maxDuration, durationCM.seconds)
            }
            for mediaType in source.allowedTypes {
                if let track = try await source.asset.loadTracks(withMediaType: mediaType).first {
                    let drivesProgress: Bool
                    if mediaType == .video && !hasVideo {
                        hasVideo = true
                        drivesProgress = true
                    } else {
                        drivesProgress = false
                    }
                    selected.append(SelectedTrack(
                        asset: source.asset,
                        track: track,
                        mediaType: mediaType,
                        drivesProgress: drivesProgress
                    ))
                }
            }
        }

        if !hasVideo, let firstIndex = selected.indices.first {
            let first = selected[firstIndex]
            selected[firstIndex] = SelectedTrack(
                asset: first.asset,
                track: first.track,
                mediaType: first.mediaType,
                drivesProgress: true
            )
        }

        guard !selected.isEmpty else {
            throw MediaKitError.missingTrack("video/audio")
        }

        let effectiveEnd = maxDuration > 0 ? min(range.endSeconds, maxDuration) : range.endSeconds
        let effectiveStart = max(0, range.startSeconds)
        guard effectiveEnd > effectiveStart else {
            throw MediaKitError.unreadableInput("裁剪区间超出媒体总时长（\(String(format: "%.2f", maxDuration))s）")
        }

        let timeRange = CMTimeRange(
            start: CMTime(seconds: effectiveStart, preferredTimescale: 600),
            end: CMTime(seconds: effectiveEnd, preferredTimescale: 600)
        )

        let fileType: AVFileType = (!hasVideo && outputURL.pathExtension.lowercased() == "m4a") ? .m4a : .mp4

        let isAllLocalFiles = sources.allSatisfy { $0.asset.url.isFileURL }
        if isAllLocalFiles {
            try await exportWithReaderWriter(
                selected: selected,
                timeRange: timeRange,
                outputURL: outputURL,
                fileType: fileType,
                onProgress: onProgress
            )
        } else {
            // Custom-scheme AVURLAsset backed by AVAssetResourceLoaderDelegate:
            // Try AVAssetReader first; if AVFoundation restricts AVAssetReader to file URLs,
            // fall back transparently to AVMutableComposition + AVAssetExportSession passthrough
            // which natively streams byte-ranges through AVAssetResourceLoaderDelegate.
            do {
                try await exportWithReaderWriter(
                    selected: selected,
                    timeRange: timeRange,
                    outputURL: outputURL,
                    fileType: fileType,
                    onProgress: onProgress
                )
            } catch let error as MediaKitError where error == .cancelled {
                throw error
            } catch {
                try Task.checkCancellationOrThrowMediaCancelled()
                try await exportWithPassthroughSession(
                    selected: selected,
                    timeRange: timeRange,
                    outputURL: outputURL,
                    fileType: fileType,
                    onProgress: onProgress
                )
            }
        }
    }

    private func exportWithReaderWriter(
        selected: [SelectedTrack],
        timeRange: CMTimeRange,
        outputURL: URL,
        fileType: AVFileType,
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

        struct PrimedTrack: @unchecked Sendable {
            let reader: AVAssetReader
            let output: AVAssetReaderTrackOutput
            let firstSample: CMSampleBuffer
            let track: AVAssetTrack
            let mediaType: AVMediaType
            let drivesProgress: Bool
        }

        var primed: [PrimedTrack] = []
        var writer: AVAssetWriter?

        let cleanup = {
            for p in primed where p.reader.status == .reading {
                p.reader.cancelReading()
            }
            if let writer, writer.status == .writing {
                writer.cancelWriting()
            }
            try? FileManager.default.removeItem(at: outputURL)
        }

        do {
            for item in selected {
                try Task.checkCancellationOrThrowMediaCancelled()

                let reader = try AVAssetReader(asset: item.asset)
                reader.timeRange = timeRange
                let output = AVAssetReaderTrackOutput(track: item.track, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw MediaKitError.unreadableInput("无法读取裁剪轨道 \(item.mediaType.rawValue)")
                }
                reader.add(output)
                guard reader.startReading() else {
                    throw MediaKitError.unreadableInput(reader.error?.localizedDescription ?? "无法开始读取片段")
                }

                if let firstSample = output.copyNextSampleBuffer() {
                    primed.append(PrimedTrack(
                        reader: reader,
                        output: output,
                        firstSample: firstSample,
                        track: item.track,
                        mediaType: item.mediaType,
                        drivesProgress: item.drivesProgress
                    ))
                } else {
                    if reader.status == .failed {
                        throw MediaKitError.unreadableInput(reader.error?.localizedDescription ?? "读取裁剪首帧失败")
                    }
                    reader.cancelReading()
                }
            }

            guard !primed.isEmpty else {
                throw MediaKitError.unreadableInput("选定时间范围内没有媒体样本")
            }

            let assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: fileType)
            writer = assetWriter

            struct ActivePipe: @unchecked Sendable {
                let primed: PrimedTrack
                let input: AVAssetWriterInput
                let queue: DispatchQueue
            }

            var pipes: [ActivePipe] = []
            var earliestPTS: CMTime = .positiveInfinity

            for (index, p) in primed.enumerated() {
                let pts = CMSampleBufferGetPresentationTimeStamp(p.firstSample)
                if pts.isValid && pts.isNumeric && CMTimeCompare(pts, earliestPTS) < 0 {
                    earliestPTS = pts
                }

                let hint = try await p.track.load(.formatDescriptions).first
                let input = AVAssetWriterInput(mediaType: p.mediaType, outputSettings: nil, sourceFormatHint: hint)
                input.expectsMediaDataInRealTime = false
                if p.mediaType == .video {
                    input.transform = (try? await p.track.load(.preferredTransform)) ?? .identity
                }
                guard assetWriter.canAdd(input) else {
                    throw MediaKitError.unsupportedFormat("AVAssetWriter 不支持裁剪轨道 \(p.mediaType.rawValue)")
                }
                assetWriter.add(input)

                let queue = DispatchQueue(
                    label: "com.linkdownloader.mediakit.clip.\(p.mediaType.rawValue).\(index).\(UUID().uuidString)",
                    qos: .utility
                )
                pipes.append(ActivePipe(primed: p, input: input, queue: queue))
            }

            guard assetWriter.startWriting() else {
                throw MediaKitError.writerFailed(assetWriter.error?.localizedDescription ?? "裁剪写入启动失败")
            }

            let sessionStart = (earliestPTS.isValid && earliestPTS.isNumeric) ? earliestPTS : timeRange.start
            assetWriter.startSession(atSourceTime: sessionStart)

            let expectedSpan = max(0.001, timeRange.duration.seconds)
            let rangeStartSec = sessionStart.seconds

            final class PumpState: @unchecked Sendable {
                private let lock = OSAllocatedUnfairLock(initialState: State())
                private struct State {
                    var cancelled = false
                    var error: Error?
                    var lastProgress: Double = -1
                    var lastReportTime: CFAbsoluteTime = 0
                }
                var isCancelled: Bool { lock.withLock { $0.cancelled } }
                var firstError: Error? { lock.withLock { $0.error } }
                func markCancelled() { lock.withLock { $0.cancelled = true } }
                func record(_ err: Error) {
                    lock.withLock { if $0.error == nil { $0.error = err } }
                }
                func shouldReport(_ value: Double, now: CFAbsoluteTime) -> Bool {
                    lock.withLock { s in
                        if s.lastProgress < 0 || (value - s.lastProgress) >= 0.02 || (now - s.lastReportTime) >= 0.1 {
                            s.lastProgress = value
                            s.lastReportTime = now
                            return true
                        }
                        return false
                    }
                }
            }

            let state = PumpState()
            let group = DispatchGroup()
            var cancelHooks: [@Sendable () -> Void] = []

            for pipe in pipes {
                group.enter()
                final class TrackBox: @unchecked Sendable {
                    var finished = false
                    var pendingFirst: CMSampleBuffer?
                    init(_ first: CMSampleBuffer) { self.pendingFirst = first }
                }
                let box = TrackBox(pipe.primed.firstSample)

                let finish: @Sendable () -> Void = {
                    guard !box.finished else { return }
                    box.finished = true
                    box.pendingFirst = nil
                    if state.isCancelled || state.firstError != nil {
                        pipe.primed.reader.cancelReading()
                    }
                    pipe.input.markAsFinished()
                    group.leave()
                }
                cancelHooks.append {
                    pipe.queue.async(execute: finish)
                }

                pipe.input.requestMediaDataWhenReady(on: pipe.queue) {
                    while pipe.input.isReadyForMoreMediaData && !box.finished {
                        if state.isCancelled {
                            finish()
                            return
                        }
                        let nextSample: CMSampleBuffer?
                        if let first = box.pendingFirst {
                            box.pendingFirst = nil
                            nextSample = first
                        } else {
                            nextSample = pipe.primed.output.copyNextSampleBuffer()
                        }

                        if let sample = nextSample {
                            if pipe.primed.drivesProgress {
                                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                                if pts.isValid && pts.isNumeric {
                                    let fraction = min(0.99, max(0.0, (pts.seconds - rangeStartSec) / expectedSpan))
                                    if state.shouldReport(fraction, now: CFAbsoluteTimeGetCurrent()) {
                                        onProgress(fraction)
                                    }
                                }
                            }
                            if !pipe.input.append(sample) {
                                state.record(MediaKitError.writerFailed("写入裁剪样本失败"))
                                finish()
                                return
                            }
                        } else {
                            if pipe.primed.reader.status == .failed {
                                state.record(pipe.primed.reader.error ?? MediaKitError.unreadableInput("读取裁剪样本失败"))
                            }
                            finish()
                            return
                        }
                    }
                }
            }

            let hooks = cancelHooks
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    group.notify(queue: DispatchQueue.global(qos: .utility)) {
                        continuation.resume()
                    }
                }
            } onCancel: {
                state.markCancelled()
                for hook in hooks { hook() }
            }

            if state.isCancelled || Task.isCancelled {
                throw MediaKitError.cancelled
            }
            if let error = state.firstError {
                if let writerError = assetWriter.error {
                    throw MediaKitError.writerFailed(writerError.localizedDescription)
                }
                throw error
            }

            await assetWriter.finishWriting()
            guard assetWriter.status == .completed else {
                throw MediaKitError.writerFailed(assetWriter.error?.localizedDescription ?? "裁剪写入未完成")
            }
        } catch {
            cleanup()
            if error is CancellationError {
                throw MediaKitError.cancelled
            }
            throw error
        }
    }

    private func exportWithPassthroughSession(
        selected: [SelectedTrack],
        timeRange: CMTimeRange,
        outputURL: URL,
        fileType: AVFileType,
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

        let exportAsset: AVAsset
        let exportTimeRange: CMTimeRange

        if selected.count == 1 || Set(selected.map { $0.asset.url }).count == 1 {
            exportAsset = selected[0].asset
            exportTimeRange = timeRange
        } else {
            let composition = AVMutableComposition()
            for item in selected {
                guard let compTrack = composition.addMutableTrack(
                    withMediaType: item.mediaType,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else {
                    throw MediaKitError.writerFailed("无法创建合成裁剪轨道")
                }
                try compTrack.insertTimeRange(timeRange, of: item.track, at: .zero)
                if item.mediaType == .video {
                    compTrack.preferredTransform = (try? await item.track.load(.preferredTransform)) ?? .identity
                }
            }
            exportAsset = composition
            exportTimeRange = CMTimeRange(start: .zero, duration: timeRange.duration)
        }

        guard let session = AVAssetExportSession(asset: exportAsset, presetName: AVAssetExportPresetPassthrough) else {
            throw MediaKitError.unsupportedFormat("无法创建直通裁剪会话")
        }
        session.outputURL = outputURL
        session.outputFileType = fileType
        session.timeRange = exportTimeRange

        let progressTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                onProgress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        defer { progressTask.cancel() }

        await withTaskCancellationHandler {
            await session.export()
        } onCancel: {
            session.cancelExport()
        }

        if Task.isCancelled || session.status == .cancelled {
            try? fm.removeItem(at: outputURL)
            throw MediaKitError.cancelled
        }

        guard session.status == .completed else {
            try? fm.removeItem(at: outputURL)
            throw MediaKitError.writerFailed(session.error?.localizedDescription ?? "远程直通裁剪失败")
        }
    }
}

// MARK: - AVAssetResourceLoaderDelegate for ldclip://

final class ClipResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private static let chunkSize: Int64 = 256 * 1024

    private let source: any ClipByteSource
    private let queue: DispatchQueue
    private let tasksLock = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: Task<Void, Never>]())

    init(source: any ClipByteSource, queue: DispatchQueue) {
        self.source = source
        self.queue = queue
        super.init()
    }

    func cancelAll() {
        let active = tasksLock.withLock { dict -> [Task<Void, Never>] in
            let values = Array(dict.values)
            dict.removeAll()
            return values
        }
        for task in active {
            task.cancel()
        }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let contentInfo = loadingRequest.contentInformationRequest {
            contentInfo.contentType = source.contentTypeUTI
            contentInfo.contentLength = source.totalBytes
            contentInfo.isByteRangeAccessSupported = true
        }

        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }

        let startOffset = dataRequest.currentOffset
        let totalBytes = source.totalBytes
        let requestedLength: Int64
        if dataRequest.requestsAllDataToEndOfResource {
            requestedLength = max(0, totalBytes - startOffset)
        } else {
            requestedLength = max(0, Int64(dataRequest.requestedLength))
        }
        let endOffset = min(totalBytes, startOffset + requestedLength)

        if startOffset >= endOffset {
            loadingRequest.finishLoading()
            return true
        }

        let key = ObjectIdentifier(loadingRequest)
        let sourceRef = self.source
        let delegateQueue = self.queue

        let task = Task.detached(priority: .utility) { [weak self] in
            var cursor = startOffset
            do {
                while cursor < endOffset {
                    if Task.isCancelled || loadingRequest.isCancelled {
                        return
                    }
                    let chunkEnd = min(endOffset, cursor + Self.chunkSize)
                    let data = try await sourceRef.readRange(start: cursor, end: chunkEnd)
                    if Task.isCancelled || loadingRequest.isCancelled {
                        return
                    }
                    if data.isEmpty {
                        break
                    }
                    let deliveredCount = Int64(data.count)
                    delegateQueue.sync {
                        if !loadingRequest.isCancelled {
                            dataRequest.respond(with: data)
                        }
                    }
                    cursor += deliveredCount
                }

                delegateQueue.async {
                    if !loadingRequest.isCancelled {
                        loadingRequest.finishLoading()
                    }
                }
            } catch {
                delegateQueue.async {
                    if !loadingRequest.isCancelled {
                        loadingRequest.finishLoading(with: error)
                    }
                }
            }
            self?.removeTask(for: key)
        }

        tasksLock.withLock { dict in
            dict[key] = task
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let key = ObjectIdentifier(loadingRequest)
        let task = tasksLock.withLock { dict in
            dict.removeValue(forKey: key)
        }
        task?.cancel()
    }

    private func removeTask(for key: ObjectIdentifier) {
        _ = tasksLock.withLock { dict in
            dict.removeValue(forKey: key)
        }
    }
}
