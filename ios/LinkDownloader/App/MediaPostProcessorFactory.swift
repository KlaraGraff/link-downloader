import CoreKit
import Foundation
import MediaKit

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
            _ = try? await runtime.call(function: PythonBridgeFunction.clipClose, argsJSON: args)
        }
    }
}

/// Wires `CoreKit.MediaPostProcessor` to concrete `MediaKit` services (`AVFoundationMuxer`,
/// `TSRemuxer`, `ImageIOGifMaker`, `AVAssetClipReader`), keeping `CoreKit` and `MediaKit`
/// free of circular package dependencies (PLAN.md §15.2 / WO-08).
enum MediaPostProcessorFactory {
    static func make(
        media: MediaServices,
        pythonRuntime: any PythonRuntime
    ) -> MediaPostProcessor {
        MediaPostProcessor(
            merge: { videoURL, audioURL, outputURL, onProgress in
                try await mapCancellation {
                    let request = MuxRequest(
                        videoURL: videoURL,
                        audioURL: audioURL,
                        outputURL: outputURL,
                        preserveDolbyVision: true
                    )
                    return try await media.muxer.merge(request, onProgress: onProgress)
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
            exportClip: { taskID, mediaKey, optionIndex, range, workDir, onProgress in
                try await mapCancellation {
                    try await exportClipViaPythonAndMediaKit(
                        taskID: taskID,
                        mediaKey: mediaKey,
                        optionIndex: optionIndex,
                        range: range,
                        workDir: workDir,
                        runtime: pythonRuntime,
                        media: media,
                        onProgress: onProgress
                    )
                }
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

    private static func exportClipViaPythonAndMediaKit(
        taskID: String,
        mediaKey: String,
        optionIndex: Int,
        range: TimeRangeSeconds,
        workDir: URL,
        runtime: any PythonRuntime,
        media: MediaServices,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> MediaPostProcessor.ClipPostProcessOutput? {
        let args = try encodeJSON([
            "task_id": taskID,
            "key": mediaKey,
            "index": optionIndex,
            "start": range.start,
            "end": range.end,
            "out_dir": workDir.path
        ])
        let raw = try await runtime.call(function: PythonBridgeFunction.clipPrepare, argsJSON: args)
        let dict = try unwrapJSONObject(raw, function: PythonBridgeFunction.clipPrepare)

        if let cancelled = dict["cancelled"] as? Bool, cancelled {
            throw MediaKitError.cancelled
        }
        if let whole = dict["whole"] as? Bool, whole {
            // Server does not support range clipping; fall back to full download pipeline.
            return nil
        }
        if let errorText = dict["error"] as? String, !errorText.isEmpty {
            throw PythonBridgeError.remoteError(code: "clip_prepare", message: errorText)
        }

        let title = (dict["title"] as? String) ?? "clip"
        let tag = (dict["tag"] as? String) ?? "片段"
        let usedIndex = intValue(dict["index"]) ?? optionIndex
        let ext = ((dict["ext"] as? String)?.isEmpty == false ? (dict["ext"] as? String) : nil) ?? "mp4"
        let note = (dict["note"] as? String) ?? ""
        let streams = (dict["streams"] as? [[String: Any]]) ?? []
        guard !streams.isEmpty else {
            return nil
        }

        let outputURL = workDir.appendingPathComponent("clip_output.\(ext)")
        let clipRange = ClipRange(startSeconds: range.start, endSeconds: range.end)
        let contentUTI = ext.lowercased() == "m4a" ? "public.mpeg-4-audio" : "public.mpeg-4"

        // Case 1: Remote byte-range streams (`id` + `size`)
        let hasDirectIDs = streams.allSatisfy { intValue($0["id"]) != nil }
        if hasDirectIDs {
            var videoSource: PythonClipByteSource?
            var audioSource: PythonClipByteSource?

            for stream in streams {
                guard let readerID = intValue(stream["id"]),
                      let size = int64Value(stream["size"]) else { continue }
                let kind = (stream["kind"] as? String) ?? "both"
                let src = PythonClipByteSource(
                    runtime: runtime,
                    readerID: readerID,
                    totalBytes: size,
                    contentTypeUTI: kind == "audio" ? "public.mpeg-4-audio" : contentUTI
                )
                if kind == "audio" && videoSource != nil {
                    audioSource = src
                } else if videoSource == nil {
                    videoSource = src
                } else if audioSource == nil {
                    audioSource = src
                }
            }

            guard let primary = videoSource else { return nil }
            let request = RemoteClipRequest(
                videoSource: primary,
                audioSource: audioSource,
                range: clipRange,
                outputURL: outputURL
            )
            let exported = try await media.clipReader.exportRemoteClip(request, onProgress: onProgress)
            return MediaPostProcessor.ClipPostProcessOutput(
                outputURL: exported,
                title: title,
                tag: tag,
                optionIndex: usedIndex,
                fileExtension: ext,
                note: note
            )
        }

        // Case 2: Local downloaded fragments (`path` + `offset`)
        var trimmedPaths: [(kind: String, url: URL)] = []
        for (idx, stream) in streams.enumerated() {
            guard let path = stream["path"] as? String, !path.isEmpty else { continue }
            let kind = (stream["kind"] as? String) ?? "both"
            let offset = doubleValue(stream["offset"]) ?? 0
            let localStart = max(0, range.start - offset)
            let localEnd = max(localStart + 0.1, range.end - offset)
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
            trimmedPaths.append((kind: kind, url: trimmed))
            onProgress(Double(idx + 1) / Double(streams.count + (streams.count > 1 ? 1 : 0)))
        }

        if trimmedPaths.count == 1 {
            onProgress(1.0)
            return MediaPostProcessor.ClipPostProcessOutput(
                outputURL: trimmedPaths[0].url,
                title: title,
                tag: tag,
                optionIndex: usedIndex,
                fileExtension: ext,
                note: note
            )
        } else if trimmedPaths.count >= 2 {
            let videoURL = trimmedPaths.first(where: { $0.kind != "audio" })?.url ?? trimmedPaths[0].url
            let audioURL = trimmedPaths.first(where: { $0.kind == "audio" })?.url ?? trimmedPaths[1].url
            let merged = try await media.muxer.merge(
                MuxRequest(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL, preserveDolbyVision: true),
                onProgress: { frac in
                    onProgress(0.6 + frac * 0.4)
                }
            )
            return MediaPostProcessor.ClipPostProcessOutput(
                outputURL: merged,
                title: title,
                tag: tag,
                optionIndex: usedIndex,
                fileExtension: ext,
                note: note
            )
        }

        return nil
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
