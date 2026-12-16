import Foundation
import os
#if canImport(Pan)
import Pan
#endif

/// Linear O(N) streaming dual-track MP4/fMP4 merger backed by Go `Eyevinn/mp4ff` (`remux.MergeMP4`)
/// inside `Pan.xcframework`.
///
/// Mirrors `GomobileTSRemuxer`: when `Pan` is directly importable by `PanKit`, `GomobileMP4Merger()`
/// binds to `RemuxMergeMP4`; when `Pan.xcframework` is linked only at the host app target, the host
/// injects the `RemuxMergeMP4` hook via `GomobileMP4Merger(minProgressInterval:merge:)`.
public struct GomobileMP4Merger: Sendable {
    /// Progress handler invoked by the Go merger. Returning `false` requests immediate cancellation.
    public typealias ProgressPredicate = @Sendable (_ fraction: Double) -> Bool

    /// Blocking merge hook backed by `RemuxMergeMP4` (always executed on a `.utility` background queue).
    public typealias MergeHook = @Sendable (
        _ videoPath: String,
        _ audioPath: String,
        _ outputPath: String,
        _ onProgress: @escaping ProgressPredicate
    ) throws -> Void

    private struct MergeState {
        var isCancelled = false
        var hasEmitted = false
        var lastEmittedFraction: Double = 0
        var lastEmitUptime: TimeInterval = 0
    }

    #if canImport(Pan)
    private final class MergeProgressHandlerBridge: NSObject, RemuxMergeProgressHandlerProtocol, @unchecked Sendable {
        private let handler: ProgressPredicate

        init(handler: @escaping ProgressPredicate) {
            self.handler = handler
        }

        func onProgress(_ fraction: Double) -> Bool {
            handler(fraction)
        }
    }
    #endif

    private let mergeHook: MergeHook
    private let minProgressInterval: TimeInterval
    private let uptimeProvider: @Sendable () -> TimeInterval

    public init(minProgressInterval: TimeInterval = 0.25) {
        self.minProgressInterval = max(0, minProgressInterval)
        self.uptimeProvider = { ProcessInfo.processInfo.systemUptime }
        #if canImport(Pan)
        self.mergeHook = { videoPath, audioPath, outputPath, onProgress in
            let bridge = MergeProgressHandlerBridge(handler: onProgress)
            var err: NSError?
            let ok = withExtendedLifetime(bridge) {
                RemuxMergeMP4(videoPath, audioPath, outputPath, bridge, &err)
            }
            if !ok {
                let message = err?.localizedDescription ?? "RemuxMergeMP4 failed"
                if message.localizedCaseInsensitiveContains("cancelled") {
                    throw CancellationError()
                }
                throw PanEngineError.transportError(message)
            }
        }
        #else
        self.mergeHook = { _, _, _, _ in
            throw PanEngineError.startupFailed(
                "Pan.xcframework 未链接到 PanKit；请在宿主目标通过 GomobileMP4Merger(merge:) 注入"
            )
        }
        #endif
    }

    public init(
        minProgressInterval: TimeInterval = 0.25,
        merge: @escaping MergeHook
    ) {
        self.init(
            minProgressInterval: minProgressInterval,
            uptimeProvider: { ProcessInfo.processInfo.systemUptime },
            merge: merge
        )
    }

    internal init(
        minProgressInterval: TimeInterval = 0.25,
        uptimeProvider: @escaping @Sendable () -> TimeInterval,
        merge: @escaping MergeHook
    ) {
        self.minProgressInterval = max(0, minProgressInterval)
        self.uptimeProvider = uptimeProvider
        self.mergeHook = merge
    }

    /// Returns `true` when the file at `url` starts with an ISOBMFF `ftyp` box (MP4 / fMP4 / M4S / M4A).
    public static func isISOBMFF(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 12), header.count >= 8 else {
            return false
        }
        let boxSize = (UInt32(header[0]) << 24)
            | (UInt32(header[1]) << 16)
            | (UInt32(header[2]) << 8)
            | UInt32(header[3])
        guard boxSize == 1 || boxSize >= 8 else {
            return false
        }
        return header[4] == 0x66 // 'f'
            && header[5] == 0x74 // 't'
            && header[6] == 0x79 // 'y'
            && header[7] == 0x70 // 'p'
    }

    /// Merges a video ISOBMFF file and an audio ISOBMFF file into a progressive MP4 off the main thread.
    ///
    /// Progress callbacks are clamped to `0...1`, monotonic, and throttled to `minProgressInterval`
    /// (with initial and final `1.0` updates preserved). Cooperative Swift task cancellation signals Go
    /// to abort immediately and throws `CancellationError`.
    public func merge(
        videoURL: URL,
        audioURL: URL,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()

        let mergeHook = self.mergeHook
        let minInterval = self.minProgressInterval
        let uptimeProvider = self.uptimeProvider
        let stateLock = OSAllocatedUnfairLock(initialState: MergeState())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    if stateLock.withLock({ $0.isCancelled }) {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    let predicate: ProgressPredicate = { rawFraction in
                        let now = uptimeProvider()
                        let decision: (shouldContinue: Bool, emitFraction: Double?) = stateLock.withLock { state in
                            if state.isCancelled {
                                return (false, nil)
                            }
                            guard rawFraction.isFinite else {
                                return (true, nil)
                            }
                            let clamped = max(state.lastEmittedFraction, min(max(rawFraction, 0), 1))
                            let shouldEmit: Bool
                            if !state.hasEmitted {
                                shouldEmit = true
                            } else if clamped >= 1.0 && state.lastEmittedFraction < 1.0 {
                                shouldEmit = true
                            } else if (now - state.lastEmitUptime) >= minInterval && clamped > state.lastEmittedFraction {
                                shouldEmit = true
                            } else {
                                shouldEmit = false
                            }
                            if shouldEmit {
                                state.hasEmitted = true
                                state.lastEmittedFraction = clamped
                                state.lastEmitUptime = now
                                return (true, clamped)
                            }
                            return (true, nil)
                        }
                        if let emitFraction = decision.emitFraction {
                            onProgress(emitFraction)
                        }
                        return decision.shouldContinue
                    }

                    do {
                        try mergeHook(videoURL.path, audioURL.path, outputURL.path, predicate)
                        if stateLock.withLock({ $0.isCancelled }) {
                            Self.removeOutputIfDistinct(outputURL, videoURL: videoURL, audioURL: audioURL)
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        let shouldEmitFinal = stateLock.withLock { state -> Bool in
                            guard state.lastEmittedFraction < 1.0 else { return false }
                            state.hasEmitted = true
                            state.lastEmittedFraction = 1.0
                            return true
                        }
                        if shouldEmitFinal {
                            onProgress(1.0)
                        }
                        continuation.resume(returning: outputURL)
                    } catch is CancellationError {
                        Self.removeOutputIfDistinct(outputURL, videoURL: videoURL, audioURL: audioURL)
                        continuation.resume(throwing: CancellationError())
                    } catch PanEngineError.cancelled {
                        Self.removeOutputIfDistinct(outputURL, videoURL: videoURL, audioURL: audioURL)
                        continuation.resume(throwing: CancellationError())
                    } catch {
                        if stateLock.withLock({ $0.isCancelled }) {
                            Self.removeOutputIfDistinct(outputURL, videoURL: videoURL, audioURL: audioURL)
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            stateLock.withLock { $0.isCancelled = true }
        }
    }

    private static func removeOutputIfDistinct(_ outputURL: URL, videoURL: URL, audioURL: URL) {
        let out = outputURL.standardizedFileURL
        guard out != videoURL.standardizedFileURL, out != audioURL.standardizedFileURL else {
            return
        }
        try? FileManager.default.removeItem(at: outputURL)
    }
}
