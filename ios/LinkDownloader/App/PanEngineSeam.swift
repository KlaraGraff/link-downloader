import CoreKit
import Foundation
import MediaKit
import PanKit
import os
#if canImport(Pan)
import Pan
#endif

/// Adapts `PanKit.GomobileTSRemuxer` to `MediaKit.TSRemuxer` without introducing cross-package dependencies.
struct PanTSRemuxerAdapter: TSRemuxer, Sendable {
    private let underlying: GomobileTSRemuxer

    init(_ underlying: GomobileTSRemuxer) {
        self.underlying = underlying
    }

    func remuxTS(inputURL: URL, outputURL: URL) async throws -> URL {
        try await underlying.remuxTS(inputURL: inputURL, outputURL: outputURL)
    }

    func remuxTSPair(videoURL: URL, audioURL: URL, outputURL: URL) async throws -> URL {
        try await underlying.remuxTSPair(videoURL: videoURL, audioURL: audioURL, outputURL: outputURL)
    }
}

/// Integration seam for WO-04 (`Pan.xcframework` / `LivePanEngine` / `GomobilePanTransport` / `GomobileTSRemuxer`).
///
/// - When `Build/Pan.xcframework` is linked into the app target (`#if canImport(Pan)`), this wires
///   `LivePanEngine(transport: GomobilePanTransport(start:send:stop:), ...)` and
///   `GomobileTSRemuxer(remux:isFragmentedMP4:freeSpace:fmp4Finalizer:)` backed directly by `Panmobile*` / `Remux*`.
/// - When `Pan.xcframework` is not yet linked, it cleanly falls back to `FakePanEngine` and `FakeTSRemuxer`
///   so the app, tests, and unsigned archive build cleanly with or without the Go xcframework.
enum PanEngineSeam {
    private static let logger = Logger(
        subsystem: "io.github.klaragraff.linkdownloader",
        category: "PanEngineSeam"
    )

    struct Assembly: Sendable {
        let engine: any PanEngine
        let tsRemuxer: any TSRemuxer
        let mp4Merger: GomobileMP4Merger?
        let isLive: Bool
    }

    #if canImport(Pan)
    private final class HostLineHandlerBridge: NSObject, PanmobileLineHandlerProtocol, @unchecked Sendable {
        let onLineHandler: @Sendable (String) -> Void

        init(onLineHandler: @escaping @Sendable (String) -> Void) {
            self.onLineHandler = onLineHandler
        }

        func onLine(_ line: String?) {
            guard let line else { return }
            onLineHandler(line)
        }
    }

    private final class MergeProgressHandlerBridge: NSObject, RemuxMergeProgressHandlerProtocol, @unchecked Sendable {
        private let handler: GomobileMP4Merger.ProgressPredicate

        init(handler: @escaping GomobileMP4Merger.ProgressPredicate) {
            self.handler = handler
        }

        func onProgress(_ fraction: Double) -> Bool {
            handler(fraction)
        }
    }

    private final class BridgeRetentionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var bridge: HostLineHandlerBridge?

        func set(_ bridge: HostLineHandlerBridge?) {
            lock.lock()
            self.bridge = bridge
            lock.unlock()
        }
    }
    #endif

    static func make(
        paths: StoragePaths,
        keychainStore: KeychainStore,
        muxer: any Muxer,
        appVersion: String
    ) -> Assembly {
        #if canImport(Pan)
        let retention = BridgeRetentionBox()
        let transport = GomobilePanTransport(
            start: { dataDir, downloadDir, version, keyHex, onLine in
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: dataDir, isDirectory: true),
                    withIntermediateDirectories: true
                )
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: downloadDir, isDirectory: true),
                    withIntermediateDirectories: true
                )
                let bridge = HostLineHandlerBridge(onLineHandler: onLine)
                retention.set(bridge)
                var err: NSError?
                let ok = PanmobileStart(dataDir, downloadDir, version, keyHex, bridge, &err)
                if !ok {
                    retention.set(nil)
                    throw PanEngineError.startupFailed(err?.localizedDescription ?? "PanmobileStart failed")
                }
            },
            send: { line in
                var err: NSError?
                let ok = PanmobileSend(line, &err)
                if !ok {
                    throw PanEngineError.transportError(err?.localizedDescription ?? "PanmobileSend failed")
                }
            },
            stop: {
                PanmobileStop()
                retention.set(nil)
            }
        )

        let config = LivePanEngineConfiguration(
            dataDir: paths.panDataDir.path,
            downloadDir: paths.documentsCategoryDir(.pan).path,
            appVersion: appVersion,
            keyHexProvider: {
                (try? keychainStore.loadOrCreateHexSecret(
                    account: StoragePaths.Keychain.panEngineKeyAccount,
                    byteCount: 32
                )) ?? ""
            }
        )
        let engine = LivePanEngine(transport: transport, configuration: config)

        let remuxer = GomobileTSRemuxer(
            remux: { inputPath, outputPath in
                var err: NSError?
                let ok = RemuxRemuxTS(inputPath, outputPath, &err)
                if !ok {
                    throw PanEngineError.transportError(err?.localizedDescription ?? "RemuxRemuxTS failed")
                }
            },
            remuxPair: { videoPath, audioPath, outputPath in
                var err: NSError?
                let ok = RemuxRemuxTSPair(videoPath, audioPath, outputPath, &err)
                if !ok {
                    throw PanEngineError.transportError(err?.localizedDescription ?? "RemuxRemuxTSPair failed")
                }
            },
            isFragmentedMP4: { path in
                RemuxIsFragmentedMP4(path)
            },
            freeSpace: { LiveDownloadQueue.defaultAvailableDiskSpace(at: $0) },
            fmp4Finalizer: { fmp4URL, outputURL in
                try await muxer.remuxFragmentedMP4(
                    inputURL: fmp4URL,
                    outputURL: outputURL,
                    onProgress: { _ in }
                )
            }
        )

        let mp4Merger = makeMP4Merger()
        logger.notice("Wired live PanEngine (GomobilePanTransport), GomobileTSRemuxer, and GomobileMP4Merger.")
        return Assembly(
            engine: engine,
            tsRemuxer: PanTSRemuxerAdapter(remuxer),
            mp4Merger: mp4Merger,
            isLive: true
        )
        #else
        _ = (paths, keychainStore, muxer, appVersion)
        logger.info("Pan.xcframework not linked; running with PanEngine seam fallback.")
        return Assembly(
            engine: FakePanEngine(),
            tsRemuxer: FakeTSRemuxer(),
            mp4Merger: nil,
            isLive: false
        )
        #endif
    }

    /// Creates a `GomobileMP4Merger` backed by `RemuxMergeMP4` when `Pan.xcframework` is linked,
    /// or `nil` when building without `Pan.xcframework` (allowing fallback to `AVFoundationMuxer`).
    static func makeMP4Merger() -> GomobileMP4Merger? {
        #if canImport(Pan)
        return GomobileMP4Merger { videoPath, audioPath, outputPath, onProgress in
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
        return nil
        #endif
    }

    /// Ensures the 64-hex-char Pan engine encryption secret exists in Keychain (off the main thread).
    static func ensureKeychainSecretProvisioned(keychainStore: KeychainStore) {
        do {
            _ = try keychainStore.loadOrCreateHexSecret(
                account: StoragePaths.Keychain.panEngineKeyAccount,
                byteCount: 32
            )
        } catch {
            logger.warning("Failed to provision Pan engine keychain secret: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Relays `PanEngineEvent` progress & task updates into `ProgressStore` (`pan:<id>` namespace)
    /// and notifies the caller whenever the active pan task count or progress batch updates.
    static func startEventRelay(
        panEngine: any PanEngine,
        progressStore: any ProgressStore,
        onTasksChanged: @escaping @Sendable ([PanTask]) -> Void,
        onCaptchaAsked: (@Sendable () -> Void)? = nil,
        onProgressBatch: (@Sendable ([PanProgressUpdate]) -> Void)? = nil,
        onTasksRemoved: (@Sendable ([String]) -> Void)? = nil
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            let stream = await panEngine.events()
            for await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .progress(_, let items):
                    let mapped = items.map { item -> TaskProgress in
                        let fraction: Double
                        if item.totalBytes > 0 {
                            fraction = min(max(Double(item.downloadedBytes) / Double(item.totalBytes), 0), 1)
                        } else {
                            fraction = 0
                        }
                        return TaskProgress(
                            taskID: LiveProgressStore.panKey(for: item.taskID),
                            fractionCompleted: fraction,
                            downloadedBytes: item.downloadedBytes,
                            totalBytes: item.totalBytes > 0 ? item.totalBytes : nil,
                            speedBytesPerSecond: item.speedBytesPerSecond,
                            stageLabel: item.phase.isEmpty ? "下载中" : item.phase
                        )
                    }
                    await progressStore.updateBatch(mapped)
                    if !items.isEmpty {
                        onProgressBatch?(items)
                    }

                case .tasksUpdated(let tasks, let removedIDs):
                    for removedID in removedIDs {
                        await progressStore.remove(taskID: LiveProgressStore.panKey(for: removedID))
                    }
                    if !removedIDs.isEmpty {
                        onTasksRemoved?(removedIDs)
                    }
                    onTasksChanged(tasks)

                case .captchaAsked:
                    onCaptchaAsked?()

                case .fatal(let message):
                    logger.error("PanEngine fatal event: \(message, privacy: .public)")

                case .ready, .addProgress, .listProgress, .tgScanProgress:
                    break
                }
            }
        }
    }
}
