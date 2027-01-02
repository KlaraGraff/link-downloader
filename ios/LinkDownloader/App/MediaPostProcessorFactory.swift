@preconcurrency import AVFoundation
import CoreKit
import Foundation
import MediaKit
import PanKit
import os

/// Bridges Python `clip_read` / `clip_close` into `MediaKit.ClipByteSource` for on-demand remote clipping.
final class PythonClipByteSource: ClipByteSource, @unchecked Sendable {
    let totalBytes: Int64
    let contentTypeUTI: String

    private let runtime: any PythonRuntime
    private let readerID: Int
    private let lock = NSLock()
    private var isClosed = false

    init(
        runtime: any PythonRuntime,
        readerID: Int,
        totalBytes: Int64,
        contentTypeUTI: String = "public.mpeg-4"
    ) {
        self.runtime = runtime
        self.readerID = readerID
        self.totalBytes = totalBytes
        self.contentTypeUTI = contentTypeUTI
    }

    func readRange(start: Int64, end: Int64) async throws -> Data {
        let args = try encodeJSON(["id": readerID, "start": start, "end": end])
        let raw = try await runtime.call(function: PythonBridgeFunction.clipRead, argsJSON: args)
        let dict = try unwrapJSONObject(raw, function: PythonBridgeFunction.clipRead)
        guard let b64 = dict["b64"] as? String, let data = Data(base64Encoded: b64) else {
            throw MediaKitError.unreadableInput("Python clip_read 返回了无效字节流")
        }
        return data
    }

    func close() async {
        let shouldClose: Bool = lock.withLock {
            if isClosed { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        if let args = try? encodeJSON(["id": readerID]) {
            await Task.detached(priority: .utility) { [runtime] in
                _ = try? await runtime.call(function: PythonBridgeFunction.clipClose, argsJSON: args)
            }.value
        }
    }
}

/// Wires `CoreKit.MediaPostProcessor` to concrete `MediaKit` / `PanKit` services (`GomobileMP4Merger`
/// with automatic `AVFoundationMuxer` fallback, `TSRemuxer`, `ImageIOGifMaker`, `AVAssetClipReader`),
/// keeping `CoreKit`, `MediaKit`, and `PanKit` free of circular package dependencies (PLAN.md §15.2 / WO-08).
enum MediaPostProcessorFactory {
    private static let logger = Logger(
        subsystem: "io.github.klaragraff.linkdownloader",
        category: "MediaPostProcessor"
    )

    static func make(
        media: MediaServices,
        pythonRuntime: any PythonRuntime,
        mp4Merger: GomobileMP4Merger? = PanEngineSeam.makeMP4Merger()
    ) -> MediaPostProcessor {
        MediaPostProcessor(
            merge: { videoURL, audioURL, outputURL, onProgress in
                try await mapCancellation {
                    try await mergeDualStreams(
                        videoURL: videoURL,
                        audioURL: audioURL,
                        outputURL: outputURL,
                        mp4Merger: mp4Merger,
                        tsRemuxer: media.tsRemuxer,
                        fallbackMuxer: media.muxer,
                        onProgress: onProgress
                    )
                }
            },
            isMPEGTS: { fileURL in
                media.muxer.isMPEGTS(at: fileURL)
            },
            remuxTS: { inputURL, outputURL in
                try await mapCancellation {
                    try await media.tsRemuxer.remuxTS(inputURL: inputURL, outputURL: outputURL)
                }
            },
            makeGIF: { sourceVideoURL, outputGIFURL, maxBytes, onProgress in
                try await mapCancellation {
                    let request = GifRequest(
                        sourceVideoURL: sourceVideoURL,
                        outputGIFURL: outputGIFURL,
                        maxBytes: maxBytes
                    )
                    let result = try await media.gifMaker.makeGIFDetailed(request, onProgress: onProgress)
                    return (url: result.outputURL, note: result.note)
                }
            },
            exportClip: { record, handle, range, workDir, onProgress in
                try await mapCancellation {
                    try await exportClipViaPythonAndMediaKit(
                        record: record,
                        handle: handle,
                        range: range,
                        workDir: workDir,
                        runtime: pythonRuntime,
                        media: media,
                        onProgress: onProgress
                    )
                }
            },
            exportLocal: { source, target, range, requireAudio in
                try await mapCancellation {
                    let asset = AVURLAsset(url: source)
                    let hasAudio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
                    guard !requireAudio || hasAudio else { throw MediaKitError.missingTrack("audio") }
                    let end: Double
                    if let range { end = range.end } else { end = try await asset.load(.duration).seconds }
                    let clip = ClipRange(startSeconds: range?.start ?? 0, endSeconds: end)
                    // Preserve valid direct M4A bytes and metadata. Combined or mislabeled
                    // inputs still go through the audio-only writer.
                    if range == nil, target.pathExtension == "m4a", source.pathExtension.lowercased() == "m4a",
                       (try? await MediaExportContract(duration: end, video: false, audio: true).verify(source)) != nil {
                        try Task.checkCancellation()
                        try? FileManager.default.removeItem(at: target)
                        try FileManager.default.copyItem(at: source, to: target)
                        return MediaPostProcessor.ExportPlan(range: nil, duration: end, video: false, audio: true)
                    }
                    let exported = try await media.clipReader.exportClip(from: source, range: clip, outputURL: target)
                    guard exported == target else { throw MediaKitError.writerFailed("导出文件路径错误") }
                    let ends = try await MediaExportContract.trackEnds(of: target)
                    return MediaPostProcessor.ExportPlan(range: range, duration: clip.durationSeconds,
                                                         video: target.pathExtension == "mp4", audio: hasAudio,
                                                         videoEnd: ends.video, audioEnd: ends.audio)
                }
            },
            verifyExport: { url, plan in
                try await MediaExportContract(duration: plan.duration, video: plan.video, audio: plan.audio,
                                              videoEnd: plan.videoEnd, audioEnd: plan.audioEnd).verify(url)
            },
            burnDanmaku: { videoURL, layoutJSONURL, outputURL, fps, areaPercent, onProgress in
                try await mapCancellation {
                    let options = DanmakuRenderOptions(
                        targetFPS: fps,
                        allowHEVCFallback: true,
                        preferFPSOverResolution: false,
                        displayAreaPercent: areaPercent
                    )
                    let result = try await media.danmakuComposer.renderWithLayout(
                        videoURL: videoURL,
                        danmakuLayoutJSONURL: layoutJSONURL,
                        outputURL: outputURL,
                        options: options,
                        onProgress: onProgress
                    )
                    return (url: result.outputURL, note: result.note)
                }
            }
        )
    }

    /// Maps `MediaKitError.cancelled` to Swift's `CancellationError` so `CoreKit.LiveDownloadQueue`
    /// classifies cancelled post-processing/muxing as `.paused`/`.cancelled` instead of `.failed`.
    private static func mapCancellation<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch MediaKitError.cancelled {
            throw CancellationError()
        }
    }

    /// Prefers Go `GomobileMP4Merger` (O(N) streaming, `hev1 -> hvc1`) when both inputs are ISOBMFF
    /// (`ftyp` header), automatically falling back to `AVFoundationMuxer` on any merge error or
    /// unplayable output while leaving the source streams intact.
    private static func mergeDualStreams(
        videoURL: URL,
        audioURL: URL,
        outputURL: URL,
        mp4Merger: GomobileMP4Merger?,
        tsRemuxer: any TSRemuxer,
        fallbackMuxer: any Muxer,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()

        // HLS with a separate sound playlist gives two MPEG-TS files. Neither merger below can open those.
        if fallbackMuxer.isMPEGTS(at: videoURL), fallbackMuxer.isMPEGTS(at: audioURL) {
            let merged = try await tsRemuxer.remuxTSPair(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL)
            try Task.checkCancellation()
            guard try await fallbackMuxer.inspectMedia(at: merged).isPlayable else {
                throw MediaKitError.remuxFailed("合并后的视频无法播放")
            }
            onProgress(1.0)
            return merged
        }

        if let mp4Merger,
           GomobileMP4Merger.isISOBMFF(at: videoURL),
           GomobileMP4Merger.isISOBMFF(at: audioURL) {
            do {
                let mergedURL = try await mp4Merger.merge(
                    videoURL: videoURL,
                    audioURL: audioURL,
                    outputURL: outputURL,
                    onProgress: { fraction in
                        onProgress(min(max(fraction, 0), 0.99))
                    }
                )
                try Task.checkCancellation()
                let info = try await fallbackMuxer.inspectMedia(at: mergedURL)
                try Task.checkCancellation()
                if info.isPlayable {
                    onProgress(1.0)
                    return mergedURL
                }
                logger.warning("GomobileMP4Merger output failed isPlayable check; falling back to AVFoundationMuxer.")
                removeOutputIfDistinct(outputURL, videoURL: videoURL, audioURL: audioURL)
            } catch is CancellationError {
                removeOutputIfDistinct(outputURL, videoURL: videoURL, audioURL: audioURL)
                throw CancellationError()
            } catch MediaKitError.cancelled {
                removeOutputIfDistinct(outputURL, videoURL: videoURL, audioURL: audioURL)
                throw CancellationError()
            } catch {
                logger.warning("GomobileMP4Merger failed (\(error.localizedDescription, privacy: .public)); falling back to AVFoundationMuxer.")
                removeOutputIfDistinct(outputURL, videoURL: videoURL, audioURL: audioURL)
            }
        }

        try Task.checkCancellation()
        let request = MuxRequest(
            videoURL: videoURL,
            audioURL: audioURL,
            outputURL: outputURL,
            preserveDolbyVision: true
        )
        return try await fallbackMuxer.merge(request, onProgress: onProgress)
    }

    private static func removeOutputIfDistinct(_ outputURL: URL, videoURL: URL, audioURL: URL) {
        let out = outputURL.standardizedFileURL
        guard out != videoURL.standardizedFileURL, out != audioURL.standardizedFileURL else {
            return
        }
        try? FileManager.default.removeItem(at: outputURL)
    }

    private static func exportClipViaPythonAndMediaKit(
        record: DownloadTaskRecord,
        handle: String,
        range: TimeRangeSeconds,
        workDir: URL,
        runtime: any PythonRuntime,
        media: MediaServices,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> MediaPostProcessor.ClipPostProcessOutput? {
        let args = try encodeJSON([
            "task_id": record.id,
            "key": handle,
            "video_key": record.mediaKey,
            "source_url": record.sourceURL,
            "title": record.title,
            "index": record.optionIndex,
            "start": range.start,
            "end": range.end,
            "out_dir": workDir.path
        ])
        let raw = try await runtime.call(function: PythonBridgeFunction.clipPrepare, argsJSON: args)
        let dict = try unwrapJSONObject(raw, function: PythonBridgeFunction.clipPrepare)

        let streams = (dict["streams"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        var readers: [Int: PythonClipByteSource] = [:]
        for stream in streams {
            guard let id = intValue(stream["id"]) else { continue }
            readers[id] = PythonClipByteSource(
                runtime: runtime, readerID: id, totalBytes: int64Value(stream["size"]) ?? 0,
                contentTypeUTI: stream["kind"] as? String == "audio" ? "public.mpeg-4-audio" : "public.mpeg-4"
            )
        }
        // Ownership starts at prepare, including malformed, mixed and stale responses.
        do {
            let result = try await exportPrepared(dict, readers: readers, record: record, range: range,
                                                  workDir: workDir, media: media, onProgress: onProgress)
            for reader in readers.values { await reader.close() }
            return result
        } catch {
            for reader in readers.values { await reader.close() }
            throw error
        }
    }

    private static func exportPrepared(
        _ dict: [String: Any], readers: [Int: PythonClipByteSource], record: DownloadTaskRecord,
        range: TimeRangeSeconds, workDir: URL, media: MediaServices,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> MediaPostProcessor.ClipPostProcessOutput? {
        if let cancelled = dict["cancelled"] as? Bool, cancelled {
            throw MediaKitError.cancelled
        }
        if let whole = dict["whole"] as? Bool, whole {
            // Server does not support range clipping; fall back to full download pipeline.
            return nil
        }
        if let errorText = dict["error"] as? String, !errorText.isEmpty {
            let code = errorText == "所选格式已失效，请重新解析" ? "key_error" : "clip_prepare"
            throw PythonBridgeError.remoteError(code: code, message: errorText)
        }

        let title = (dict["title"] as? String) ?? "clip"
        guard dict["video_key"] as? String == record.mediaKey, title == record.title else {
            throw PythonBridgeError.remoteError(code: "key_error", message: "下载选项已失效")
        }
        let tag = (dict["tag"] as? String) ?? "片段"
        let usedIndex = intValue(dict["index"]) ?? record.optionIndex
        guard usedIndex == record.optionIndex else {
            throw PythonBridgeError.remoteError(code: "key_error", message: "下载选项已失效")
        }
        let ext = ((dict["ext"] as? String)?.isEmpty == false ? (dict["ext"] as? String) : nil) ?? "mp4"
        let note = (dict["note"] as? String) ?? ""
        let streams = (dict["streams"] as? [[String: Any]]) ?? []
        let kinds = streams.compactMap { $0["kind"] as? String }
        guard kinds.count == streams.count, [["both"], ["audio"], ["video", "audio"]].contains(kinds),
              ext == (kinds == ["audio"] ? "m4a" : "mp4") else {
            throw MediaKitError.unsupportedFormat("片段轨道或封装格式错误")
        }

        let outputURL = workDir.appendingPathComponent("clip_output.\(ext)")
        let clipRange = ClipRange(startSeconds: range.start, endSeconds: range.end)
        if !readers.isEmpty {
            let sources = streams.compactMap { intValue($0["id"]).flatMap { readers[$0] } }
            guard sources.count == streams.count, readers.count == streams.count else {
                throw MediaKitError.unsupportedFormat("无法同时裁剪远程与本地轨道")
            }
            let request = RemoteClipRequest(
                videoSource: sources[0],
                audioSource: sources.count == 2 ? sources[1] : nil,
                range: clipRange,
                outputURL: outputURL
            )
            let exported = try await media.clipReader.exportRemoteClip(request, onProgress: onProgress)
            guard exported == outputURL else { throw MediaKitError.writerFailed("导出文件路径错误") }
            let ends = try await MediaExportContract.trackEnds(of: exported)
            return MediaPostProcessor.ClipPostProcessOutput(
                outputURL: exported,
                title: title,
                tag: tag,
                optionIndex: usedIndex,
                fileExtension: ext,
                note: note,
                videoEnd: ends.video,
                audioEnd: ends.audio
            )
        }

        // Case 2: Local downloaded fragments (`path` + `offset`)
        var trimmedPaths: [URL] = []
        for (idx, stream) in streams.enumerated() {
            guard let path = stream["path"] as? String, !path.isEmpty else {
                throw MediaKitError.unreadableInput("片段缺少媒体文件")
            }
            let kind = (stream["kind"] as? String) ?? "both"
            guard let offset = doubleValue(stream["offset"]), offset.isFinite, offset <= range.start else {
                throw MediaKitError.unreadableInput("片段起始时间超出范围")
            }
            let localStart = range.start - offset
            let localEnd = range.end - offset
            let sourceURL = URL(fileURLWithPath: path)
            let targetURL = streams.count == 1
                ? outputURL
                : workDir.appendingPathComponent("clip_stream_\(idx).\(kind == "audio" ? "m4a" : "mp4")")

            let effectiveSource: URL
            if media.muxer.isMPEGTS(at: sourceURL) {
                let remuxed = workDir.appendingPathComponent("clip_remux_\(idx).mp4")
                effectiveSource = try await media.tsRemuxer.remuxTS(inputURL: sourceURL, outputURL: remuxed)
            } else {
                effectiveSource = sourceURL
            }

            let trimmed = try await media.clipReader.exportClip(
                from: effectiveSource,
                range: ClipRange(startSeconds: localStart, endSeconds: localEnd),
                outputURL: targetURL
            )
            guard trimmed == targetURL else { throw MediaKitError.writerFailed("导出文件路径错误") }
            trimmedPaths.append(trimmed)
            onProgress(Double(idx + 1) / Double(streams.count + (streams.count > 1 ? 1 : 0)))
        }

        if trimmedPaths.count == 1 {
            onProgress(1.0)
            let ends = try await MediaExportContract.trackEnds(of: trimmedPaths[0])
            return MediaPostProcessor.ClipPostProcessOutput(
                outputURL: trimmedPaths[0],
                title: title,
                tag: tag,
                optionIndex: usedIndex,
                fileExtension: ext,
                note: note,
                videoEnd: ends.video,
                audioEnd: ends.audio
            )
        } else if trimmedPaths.count == 2 {
            let videoURL = trimmedPaths[0]
            let audioURL = trimmedPaths[1]
            let merged = try await media.muxer.merge(
                MuxRequest(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL, preserveDolbyVision: true),
                onProgress: { frac in
                    onProgress(0.6 + frac * 0.4)
                }
            )
            let videoEnd = try await MediaExportContract.trackEnds(of: videoURL).video
            let audioEnd = try await MediaExportContract.trackEnds(of: audioURL).audio
            try await MediaExportContract(duration: range.duration, video: true, audio: true,
                                          videoEnd: videoEnd, audioEnd: audioEnd).verify(merged)
            let ends = try await MediaExportContract.trackEnds(of: merged)
            return MediaPostProcessor.ClipPostProcessOutput(
                outputURL: merged,
                title: title,
                tag: tag,
                optionIndex: usedIndex,
                fileExtension: ext,
                note: note,
                videoEnd: ends.video,
                audioEnd: ends.audio
            )
        }

        throw MediaKitError.missingTrack("video/audio")
    }
}

// MARK: - Lightweight Local JSON Helpers

private func encodeJSON(_ object: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: object)
    guard let string = String(data: data, encoding: .utf8) else {
        throw PythonBridgeError.encodingFailed("UTF-8 encoding failed")
    }
    return string
}

private func unwrapJSONObject(_ raw: String, function: String) throws -> [String: Any] {
    guard let data = raw.data(using: .utf8),
          let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw PythonBridgeError.decodingFailed("\(function): expected JSON object")
    }
    if let ok = obj["ok"] as? Bool {
        if !ok {
            let code = (obj["code"] as? String) ?? "remote_error"
            let message = (obj["error"] as? String) ?? "Python 调用失败"
            throw PythonBridgeError.remoteError(code: code, message: message)
        }
        if let inner = obj["data"] as? [String: Any] {
            return inner
        }
    }
    return obj
}

private func intValue(_ raw: Any?) -> Int? {
    if let v = raw as? Int { return v }
    if let v = raw as? Int64 { return Int(v) }
    if let v = raw as? Double { return Int(v) }
    return nil
}

private func int64Value(_ raw: Any?) -> Int64? {
    if let v = raw as? Int64 { return v }
    if let v = raw as? Int { return Int64(v) }
    if let v = raw as? Double { return Int64(v) }
    return nil
}

private func doubleValue(_ raw: Any?) -> Double? {
    if let v = raw as? Double { return v }
    if let v = raw as? Int { return Double(v) }
    if let v = raw as? Int64 { return Double(v) }
    return nil
}
