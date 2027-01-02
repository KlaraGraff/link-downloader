@preconcurrency import AVFoundation
import CoreKit
import CoreMedia
import CoreVideo
import Foundation
import MediaKit
import PanKit
import XCTest
import os
@testable import LinkDownloader

final class MP4MergerWiringTests: XCTestCase {
    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeFakeISOBMFF(to url: URL, payload: String) throws {
        var data = Data()
        var beSize = UInt32(24).bigEndian
        withUnsafeBytes(of: &beSize) { data.append(contentsOf: $0) }
        data.append(contentsOf: "ftypisom".utf8)
        data.append(contentsOf: [UInt8](repeating: 0, count: 12))
        data.append(contentsOf: payload.utf8)
        try data.write(to: url)
    }

    private struct SpyMuxer: Muxer {
        let inspectResult: @Sendable (URL) async throws -> MediaFileInfo
        let onMerge: @Sendable (MuxRequest, @escaping @Sendable (Double) -> Void) async throws -> URL
        var tsFiles = false

        func merge(_ request: MuxRequest, onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            try await onMerge(request, onProgress)
        }

        func remuxFragmentedMP4(
            inputURL: URL,
            outputURL: URL,
            onProgress: @escaping @Sendable (Double) -> Void
        ) async throws -> URL {
            onProgress(1.0)
            return outputURL
        }

        func inspectMedia(at url: URL) async throws -> MediaFileInfo {
            try await inspectResult(url)
        }

        func isMPEGTS(at url: URL) -> Bool { tsFiles }
    }

    private struct SpyTSRemuxer: TSRemuxer {
        func remuxTS(inputURL: URL, outputURL: URL) async throws -> URL {
            throw MediaKitError.remuxFailed("one file alone loses the offset")
        }

        func remuxTSPair(videoURL: URL, audioURL: URL, outputURL: URL) async throws -> URL {
            try Data("\(videoURL.lastPathComponent)+\(audioURL.lastPathComponent)".utf8).write(to: outputURL)
            return outputURL
        }
    }

    private func makeMediaServices(muxer: any Muxer, tsRemuxer: any TSRemuxer = FakeTSRemuxer()) -> MediaServices {
        MediaServices(
            muxer: muxer,
            tsRemuxer: tsRemuxer,
            mediaCaps: FakeMediaCaps(),
            gifMaker: FakeGifMaker(),
            livePhotoWriter: FakeLivePhotoWriter(),
            clipReader: FakeClipReader(),
            danmakuComposer: FakeDanmakuComposer()
        )
    }

    private enum Probe { case fallback, silent, multiple, direct, validAudio, legacy, ordinary, shortSound }

    private actor SelectionRuntime: PythonRuntime {
        let source: URL
        let extract: Bool
        let mixed: Bool
        let probe: Probe?
        var closed = 0

        init(_ source: URL, extract: Bool, mixed: Bool, probe: Probe? = nil) {
            self.probe = probe
            self.source = source
            self.extract = extract
            self.mixed = mixed
        }

        func start() async throws {}
        func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
        func diagnostics() async -> RuntimeDiagnostics { await FakePythonRuntime().diagnostics() }
        func call(function: String, argsJSON: String) async throws -> String {
            var response: [String: Any] = ["title": "Test", "video_key": "test", "ext": "mp4"]
            switch function {
            case PythonBridgeFunction.clipPrepare:
                if mixed {
                    response["streams"] = [["kind": "video", "id": 12, "size": 32],
                                           ["kind": "audio", "path": source.path, "offset": 0]]
                } else {
                    response["whole"] = true
                    response["error"] = "No ranges"
                }
            case PythonBridgeFunction.download:
                let args = try JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]
                let work = URL(fileURLWithPath: try XCTUnwrap(args?["out_dir"] as? String))
                let target = work.appendingPathComponent((probe == .direct || probe == .validAudio) ? "download.m4a" : "download.mp4")
                try FileManager.default.copyItem(at: source, to: target)
                response["files"] = [target.path]
                response["extractAudio"] = extract
                if probe == .fallback {
                    response["index"] = 1
                    response["fallback"] = "720p"
                }
                if probe == .direct || probe == .validAudio {
                    response["audioOnly"] = true
                    response["ext"] = "m4a"
                }
            case PythonBridgeFunction.clipClose:
                closed += 1
            default: break
            }
            return String(decoding: try JSONSerialization.data(withJSONObject: ["ok": true, "data": response]),
                          as: UTF8.self)
        }
    }

    func testWholeClipAndExtractAudioSaveOnlyRequestedMedia() async throws {
        let root = try makeTempDir(prefix: "selection")
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("v.mp4")
        let audio = root.appendingPathComponent("a.m4a")
        try await Self.writeSyntheticH264Video(to: video, durationSeconds: 3)
        try await Self.writeSyntheticAACAudio(to: audio, durationSeconds: 3)
        let muxer = AVFoundationMuxer()
        let source = try await muxer.merge(MuxRequest(videoURL: video, audioURL: audio,
                                                      outputURL: root.appendingPathComponent("combined.mp4")),
                                           onProgress: { _ in })
        let paths = StoragePaths(applicationSupport: root.appendingPathComponent("support"),
                                 documents: root.appendingPathComponent("docs"), caches: root.appendingPathComponent("cache"))
        for (extract, clip, mixed) in [(false, true, false), (true, false, false), (true, true, false), (false, true, true)] {
            let runtime = SelectionRuntime(source, extract: extract, mixed: mixed)
            let media = MediaServices(muxer: muxer, mediaCaps: FakeMediaCaps(), gifMaker: FakeGifMaker(),
                                      livePhotoWriter: FakeLivePhotoWriter(), clipReader: AVAssetClipReader(),
                                      danmakuComposer: FakeDanmakuComposer())
            let processor = MediaPostProcessorFactory.make(media: media, pythonRuntime: runtime, mp4Merger: nil)
            let queue = LiveDownloadQueue(
                store: FakeDownloadStore(), progressStore: FakeProgressStore(), pythonRuntime: runtime,
                mediaSaver: NativeMediaSaver(paths: paths), library: FakeLibrary(),
                backgroundTransfer: FakeBackgroundTransfer(), netGuard: FakeNetGuard(),
                preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .files)),
                paths: paths, postProcessor: processor, notifier: NoopNotifier())
            let item = ParsedMedia(id: "id", key: "key", videoKey: "test", title: "Test", platform: "test",
                                   sourceURL: "https://example.invalid", options: [])
            _ = try await queue.enqueue(media: item, optionIndex: 0, flags: DownloadFlags(),
                                        clipRange: clip ? TimeRangeSeconds(start: 1.4, end: 2.4) : nil,
                                        pickedImageIndices: nil)
            for _ in 0..<250 {
                let status = await queue.tasks().first?.status
                if status == .done || status == .failed { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let result = await queue.tasks().first
            if mixed {
                XCTAssertEqual(result?.status, .failed)
                XCTAssertNil(result?.savedURI)
                let closed = await runtime.closed
                XCTAssertEqual(closed, 1)
                continue
            }
            XCTAssertEqual(result?.status, .done, result?.errorMessage ?? "")
            let saved = try XCTUnwrap(result?.savedURI.flatMap(URL.init(string:)))
            XCTAssertEqual(saved.pathExtension, extract ? "m4a" : "mp4")
            try await MediaExportContract(duration: clip ? 1 : 3, video: !extract, audio: true).verify(saved)
        }
    }

    func testTwoStreamClipRejectsSilentFallback() async throws {
        try await runProbe(.fallback)
        try await runProbe(.silent)
    }

    func testClipRejectsMultipleEmbeddedAudioTracks() async throws {
        try await runProbe(.multiple)
    }

    func testDirectM4AWithVideoIsExtracted() async throws {
        try await runProbe(.direct)
        try await runProbe(.validAudio)
    }

    func testLegacyAudioRetryCannotSaveRemuxedVideo() async throws {
        try await runProbe(.legacy)
    }

    /// The sound ends 0.5 s before the picture, and the clip goes up to the end of the picture.
    func testClipWithShorterSoundIsSaved() async throws {
        try await runProbe(.shortSound)
    }

    func testOrdinaryVideoIsUnchanged() async throws {
        try await runProbe(.ordinary)
    }

    private func runProbe(_ probe: Probe) async throws {
        let root = try makeTempDir(prefix: "review")
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("v.mp4")
        try await Self.writeSyntheticH264Video(to: video, durationSeconds: 5)
        var source = video
        if probe != .silent && probe != .fallback {
            let audio = root.appendingPathComponent("a.m4a")
            try await Self.writeSyntheticAACAudio(to: audio, durationSeconds: probe == .shortSound ? 4.5 : 5)
            let composition = AVMutableComposition()
            let span = CMTimeRange(start: .zero, duration: CMTime(value: 5, timescale: 1))
            let types: [AVMediaType] = probe == .multiple ? [.video, .audio, .audio] : [.video, .audio]
            for type in types {
                let asset = AVURLAsset(url: type == .video ? video : audio)
                let tracks = try await asset.loadTracks(withMediaType: type)
                let destination = try XCTUnwrap(composition.addMutableTrack(withMediaType: type,
                                                                           preferredTrackID: kCMPersistentTrackID_Invalid))
                let length = type == .audio && probe == .shortSound
                    ? CMTimeRange(start: .zero, duration: CMTime(value: 9, timescale: 2)) : span
                try destination.insertTimeRange(length, of: XCTUnwrap(tracks.first), at: .zero)
            }
            source = root.appendingPathComponent("combined.mp4")
            let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
            session.outputURL = source
            session.outputFileType = .mp4
            await session.export()
            let tracks = try await AVURLAsset(url: source).loadTracks(withMediaType: .audio)
            XCTAssertEqual(tracks.count, types.count - 1)
            if probe == .validAudio { source = audio }
        }
        let paths = StoragePaths.temporary(root: root)
        let store = FakeDownloadStore()
        let runtime = SelectionRuntime(source, extract: false, mixed: false, probe: probe)
        let media = MediaServices(muxer: AVFoundationMuxer(), mediaCaps: FakeMediaCaps(), gifMaker: FakeGifMaker(),
                                  livePhotoWriter: FakeLivePhotoWriter(), clipReader: AVAssetClipReader(),
                                  danmakuComposer: FakeDanmakuComposer())
        let queue = LiveDownloadQueue(
            store: store, progressStore: FakeProgressStore(), pythonRuntime: runtime,
            mediaSaver: NativeMediaSaver(paths: paths), library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(), netGuard: FakeNetGuard(),
            preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .files)),
            paths: paths, postProcessor: MediaPostProcessorFactory.make(media: media, pythonRuntime: runtime, mp4Merger: nil),
            notifier: NoopNotifier())
        if probe == .legacy {
            let work = paths.workDirectory(forTaskID: "legacy")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: work.appendingPathComponent("remux.mp4"))
            let manifest: [String: Any] = [
                "taskID": "legacy", "title": "Test", "sourceURL": "https://example.invalid", "mediaKey": "test",
                "filename": "remux.mp4", "fileSizeBytes": try Data(contentsOf: source).count, "tag": "音频",
                "usedIndex": 0, "fileExtension": "mp4", "subs": [], "burnedDanmaku": false, "notes": []
            ]
            try JSONSerialization.data(withJSONObject: manifest).write(to: work.appendingPathComponent(".merged_ready.json"))
            try await store.upsertTask(DownloadTaskRecord(
                id: "legacy", title: "Test", platform: "test", optionLabel: "仅音频 · 提取 M4A · 需下载视频 101 B",
                status: .failed, mediaKey: "test", sourceURL: "https://example.invalid", savedTag: "音频",
                workDirectory: work.path))
            await queue.recoverAfterLaunch()
            await queue.retry(taskID: "legacy")
        } else {
            let option = probe == .direct || probe == .validAudio
                ? MediaOption(id: 0, label: "仅音频 · AAC · M4A", container: "m4a", kind: .audio)
                : MediaOption(id: 0, label: "720p", container: "mp4", streamCount: probe == .fallback ? 2 : 1)
            let item = ParsedMedia(id: "id", key: "key", videoKey: "test", title: "Test", platform: "test",
                                   sourceURL: "https://example.invalid", options: [option])
            let clip = probe == .direct || probe == .validAudio || probe == .ordinary ? nil
                : probe == .shortSound ? TimeRangeSeconds(start: 3, end: 5) : TimeRangeSeconds(start: 1.4, end: 2.4)
            _ = try await queue.enqueue(media: item, optionIndex: 0, flags: DownloadFlags(),
                                        clipRange: clip, pickedImageIndices: nil)
        }
        for _ in 0..<250 {
            let status = await queue.tasks().first?.status
            if status == .done || status == .failed { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let result = await queue.tasks().first
        if probe == .fallback || probe == .multiple {
            XCTAssertEqual(result?.status, .failed)
            XCTAssertNil(result?.savedURI)
            return
        }
        XCTAssertEqual(result?.status, .done, result?.errorMessage ?? "")
        let saved = try XCTUnwrap(result?.savedURI.flatMap(URL.init(string:)))
        if probe == .ordinary || probe == .validAudio {
            XCTAssertEqual(try Data(contentsOf: saved), try Data(contentsOf: source))
        } else if probe == .direct || probe == .legacy {
            XCTAssertEqual(saved.pathExtension, "m4a")
            try await MediaExportContract(duration: 5, video: false, audio: true).verify(saved)
        } else if probe == .shortSound {
            try await MediaExportContract(duration: 2, video: true, audio: true, audioEnd: 1.5).verify(saved)
        } else {
            try await MediaExportContract(duration: 1, video: true, audio: false).verify(saved)
        }
    }

    // MARK: - Unit Tests (Routing, Fallback, Progress, Cancellation)

    func testUsesGoMergerForISOBMFFAndVerifiesPlayableOutput() async throws {
        let dir = try makeTempDir(prefix: "wiring-happy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("video.m4s")
        let audioURL = dir.appendingPathComponent("audio.m4s")
        let outputURL = dir.appendingPathComponent("merged.mp4")
        try writeFakeISOBMFF(to: videoURL, payload: "v")
        try writeFakeISOBMFF(to: audioURL, payload: "a")

        let goCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let inspectCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let fallbackCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let progressEvents = OSAllocatedUnfairLock<[Double]>(initialState: [])

        let merger = GomobileMP4Merger(minProgressInterval: 0) { _, _, outPath, onProgress in
            goCalled.withLock { $0 = true }
            _ = onProgress(0.0)
            _ = onProgress(0.5)
            try Data("go-merged".utf8).write(to: URL(fileURLWithPath: outPath))
            _ = onProgress(1.0)
        }

        let spyMuxer = SpyMuxer(
            inspectResult: { url in
                inspectCalled.withLock { $0 = true }
                XCTAssertEqual(url, outputURL)
                return MediaFileInfo(isPlayable: true)
            },
            onMerge: { request, _ in
                fallbackCalled.withLock { $0 = true }
                return request.outputURL
            }
        )

        let processor = MediaPostProcessorFactory.make(
            media: makeMediaServices(muxer: spyMuxer),
            pythonRuntime: FakePythonRuntime(),
            mp4Merger: merger
        )

        let result = try await processor.merge(videoURL, audioURL, outputURL) { fraction in
            progressEvents.withLock { $0.append(fraction) }
        }

        XCTAssertEqual(result, outputURL)
        XCTAssertTrue(goCalled.withLock { $0 })
        XCTAssertTrue(inspectCalled.withLock { $0 })
        XCTAssertFalse(fallbackCalled.withLock { $0 })
        XCTAssertEqual(progressEvents.withLock { $0.last }, 1.0)
        XCTAssertEqual(try String(contentsOf: outputURL, encoding: .utf8), "go-merged")
    }

    /// HLS with a separate sound playlist: two MPEG-TS files go through one conversion, never through the mergers.
    func testTwoTSFilesAreConvertedTogether() async throws {
        let dir = try makeTempDir(prefix: "wiring-ts")
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("merged.mp4")
        for playable in [true, false] {
            let muxer = SpyMuxer(inspectResult: { _ in MediaFileInfo(isPlayable: playable) },
                                 onMerge: { _, _ in throw MediaKitError.unsupportedFormat("ts") }, tsFiles: true)
            let processor = MediaPostProcessorFactory.make(
                media: makeMediaServices(muxer: muxer, tsRemuxer: SpyTSRemuxer()),
                pythonRuntime: FakePythonRuntime(),
                mp4Merger: GomobileMP4Merger { _, _, _, _ in throw MediaKitError.unsupportedFormat("ts") }
            )
            do {
                let merged = try await processor.merge(dir.appendingPathComponent("v.ts"), dir.appendingPathComponent("a.ts"), output) { _ in }
                XCTAssertTrue(playable, "an MP4 that cannot be played must not count as a result")
                XCTAssertEqual(try String(contentsOf: merged, encoding: .utf8), "v.ts+a.ts")
            } catch {
                XCTAssertFalse(playable, "\(error)")
            }
        }
    }

    func testFallsBackToAVFoundationMuxerWhenGoMergerThrowsAndPreservesSources() async throws {
        let dir = try makeTempDir(prefix: "wiring-fallback-err")
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("video.m4s")
        let audioURL = dir.appendingPathComponent("audio.m4s")
        let outputURL = dir.appendingPathComponent("merged.mp4")
        try writeFakeISOBMFF(to: videoURL, payload: "orig-video")
        try writeFakeISOBMFF(to: audioURL, payload: "orig-audio")
        let originalVideoData = try Data(contentsOf: videoURL)
        let originalAudioData = try Data(contentsOf: audioURL)

        let fallbackCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let sawStaleOutputBeforeFallback = OSAllocatedUnfairLock<Bool>(initialState: false)

        let failingMerger = GomobileMP4Merger(minProgressInterval: 0) { _, _, outPath, _ in
            try Data("corrupt-partial".utf8).write(to: URL(fileURLWithPath: outPath))
            throw PanEngineError.transportError("unsupported trun")
        }

        let spyMuxer = SpyMuxer(
            inspectResult: { _ in MediaFileInfo(isPlayable: true) },
            onMerge: { request, onProgress in
                fallbackCalled.withLock { $0 = true }
                if FileManager.default.fileExists(atPath: request.outputURL.path) {
                    sawStaleOutputBeforeFallback.withLock { $0 = true }
                }
                try Data("avf-merged".utf8).write(to: request.outputURL)
                onProgress(1.0)
                return request.outputURL
            }
        )

        let processor = MediaPostProcessorFactory.make(
            media: makeMediaServices(muxer: spyMuxer),
            pythonRuntime: FakePythonRuntime(),
            mp4Merger: failingMerger
        )

        let result = try await processor.merge(videoURL, audioURL, outputURL) { _ in }

        XCTAssertEqual(result, outputURL)
        XCTAssertTrue(fallbackCalled.withLock { $0 })
        XCTAssertFalse(sawStaleOutputBeforeFallback.withLock { $0 }, "Partial Go output must be deleted before fallback")
        XCTAssertEqual(try String(contentsOf: outputURL, encoding: .utf8), "avf-merged")
        XCTAssertEqual(try Data(contentsOf: videoURL), originalVideoData, "Source video stream must remain intact")
        XCTAssertEqual(try Data(contentsOf: audioURL), originalAudioData, "Source audio stream must remain intact")
    }

    func testFallsBackToAVFoundationMuxerWhenOutputIsNotPlayableAndPreservesSources() async throws {
        let dir = try makeTempDir(prefix: "wiring-fallback-unplayable")
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("video.m4s")
        let audioURL = dir.appendingPathComponent("audio.m4s")
        let outputURL = dir.appendingPathComponent("merged.mp4")
        try writeFakeISOBMFF(to: videoURL, payload: "orig-video")
        try writeFakeISOBMFF(to: audioURL, payload: "orig-audio")

        let fallbackCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let sawOneBeforeFallback = OSAllocatedUnfairLock<Bool>(initialState: false)
        let progressEvents = OSAllocatedUnfairLock<[Double]>(initialState: [])

        let unplayableMerger = GomobileMP4Merger(minProgressInterval: 0) { _, _, outPath, onProgress in
            _ = onProgress(0.5)
            try Data("unplayable-go-mp4".utf8).write(to: URL(fileURLWithPath: outPath))
            _ = onProgress(1.0)
        }

        let spyMuxer = SpyMuxer(
            inspectResult: { _ in MediaFileInfo(isPlayable: false) },
            onMerge: { request, onProgress in
                fallbackCalled.withLock { $0 = true }
                if progressEvents.withLock({ $0.contains(where: { $0 >= 1.0 }) }) {
                    sawOneBeforeFallback.withLock { $0 = true }
                }
                XCTAssertFalse(
                    FileManager.default.fileExists(atPath: request.outputURL.path),
                    "Unplayable Go output must be removed before AVFoundation fallback"
                )
                try Data("avf-playable".utf8).write(to: request.outputURL)
                onProgress(1.0)
                return request.outputURL
            }
        )

        let processor = MediaPostProcessorFactory.make(
            media: makeMediaServices(muxer: spyMuxer),
            pythonRuntime: FakePythonRuntime(),
            mp4Merger: unplayableMerger
        )

        let result = try await processor.merge(videoURL, audioURL, outputURL) { fraction in
            progressEvents.withLock { $0.append(fraction) }
        }

        XCTAssertEqual(result, outputURL)
        XCTAssertTrue(fallbackCalled.withLock { $0 })
        XCTAssertFalse(sawOneBeforeFallback.withLock { $0 }, "Progress 1.0 must not fire before playability check passes")
        XCTAssertEqual(try String(contentsOf: outputURL, encoding: .utf8), "avf-playable")
        XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
    }

    func testSkipsGoMergerForNonISOBMFFInputs() async throws {
        let dir = try makeTempDir(prefix: "wiring-non-isobmff")
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("video.webm")
        let audioURL = dir.appendingPathComponent("audio.m4s")
        let outputURL = dir.appendingPathComponent("merged.mp4")
        try Data([0x1A, 0x45, 0xDF, 0xA3, 0x01, 0x02, 0x03, 0x04]).write(to: videoURL)
        try writeFakeISOBMFF(to: audioURL, payload: "a")

        let goCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let fallbackCalled = OSAllocatedUnfairLock<Bool>(initialState: false)

        let merger = GomobileMP4Merger { _, _, _, _ in
            goCalled.withLock { $0 = true }
        }
        let spyMuxer = SpyMuxer(
            inspectResult: { _ in MediaFileInfo(isPlayable: true) },
            onMerge: { request, onProgress in
                fallbackCalled.withLock { $0 = true }
                onProgress(1.0)
                return request.outputURL
            }
        )

        let processor = MediaPostProcessorFactory.make(
            media: makeMediaServices(muxer: spyMuxer),
            pythonRuntime: FakePythonRuntime(),
            mp4Merger: merger
        )

        _ = try await processor.merge(videoURL, audioURL, outputURL) { _ in }
        XCTAssertFalse(goCalled.withLock { $0 })
        XCTAssertTrue(fallbackCalled.withLock { $0 })
    }

    func testCancellationInGoMergerPropagatesCancellationErrorWithoutFallback() async throws {
        let dir = try makeTempDir(prefix: "wiring-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("video.m4s")
        let audioURL = dir.appendingPathComponent("audio.m4s")
        let outputURL = dir.appendingPathComponent("merged.mp4")
        try writeFakeISOBMFF(to: videoURL, payload: "v")
        try writeFakeISOBMFF(to: audioURL, payload: "a")

        let entered = expectation(description: "Go merge hook started")
        let resumeHook = DispatchSemaphore(value: 0)
        let fallbackCalled = OSAllocatedUnfairLock<Bool>(initialState: false)

        let merger = GomobileMP4Merger(minProgressInterval: 0) { _, _, outPath, onProgress in
            try Data("partial".utf8).write(to: URL(fileURLWithPath: outPath))
            _ = onProgress(0.2)
            entered.fulfill()
            _ = resumeHook.wait(timeout: .now() + 5)
            if !onProgress(0.4) {
                throw CancellationError()
            }
        }
        let spyMuxer = SpyMuxer(
            inspectResult: { _ in MediaFileInfo(isPlayable: true) },
            onMerge: { request, _ in
                fallbackCalled.withLock { $0 = true }
                return request.outputURL
            }
        )

        let processor = MediaPostProcessorFactory.make(
            media: makeMediaServices(muxer: spyMuxer),
            pythonRuntime: FakePythonRuntime(),
            mp4Merger: merger
        )

        let task = Task {
            try await processor.merge(videoURL, audioURL, outputURL) { _ in }
        }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        resumeHook.signal()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertFalse(fallbackCalled.withLock { $0 }, "Cancellation must NOT fall back to AVFoundationMuxer")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
    }

    // MARK: - Live Pan.xcframework Integration Test (RemuxMergeMP4 + Real AVFoundation Playability)

    func testLivePanEngineSeamRemuxMergeMP4ProducesPlayableAssetWithoutFallback() async throws {
        #if canImport(Pan)
        let merger = try XCTUnwrap(
            PanEngineSeam.makeMP4Merger(),
            "PanEngineSeam.makeMP4Merger() must return a live GomobileMP4Merger when Pan.xcframework is linked"
        )

        let dir = try makeTempDir(prefix: "wiring-live-pan")
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("video.mp4")
        let audioURL = dir.appendingPathComponent("audio.m4a")
        let outputURL = dir.appendingPathComponent("merged.mp4")

        try await Self.writeSyntheticH264Video(to: videoURL, durationSeconds: 1.0)
        try await Self.writeSyntheticAACAudio(to: audioURL, durationSeconds: 1.0)

        let realMuxer = AVFoundationMuxer()
        let fallbackCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let spyMuxer = SpyMuxer(
            inspectResult: { url in
                try await realMuxer.inspectMedia(at: url)
            },
            onMerge: { request, onProgress in
                fallbackCalled.withLock { $0 = true }
                return try await realMuxer.merge(request, onProgress: onProgress)
            }
        )

        let processor = MediaPostProcessorFactory.make(
            media: makeMediaServices(muxer: spyMuxer),
            pythonRuntime: FakePythonRuntime(),
            mp4Merger: merger
        )

        let progressEvents = OSAllocatedUnfairLock<[Double]>(initialState: [])
        let resultURL = try await processor.merge(videoURL, audioURL, outputURL) { fraction in
            progressEvents.withLock { $0.append(fraction) }
        }

        XCTAssertEqual(resultURL, outputURL)
        XCTAssertFalse(fallbackCalled.withLock { $0 }, "Live Go RemuxMergeMP4 should succeed without falling back")
        XCTAssertEqual(progressEvents.withLock { $0.last }, 1.0)

        let info = try await realMuxer.inspectMedia(at: resultURL)
        XCTAssertTrue(info.isPlayable, "Go-merged MP4 must be playable by AVFoundation")
        XCTAssertEqual(info.width, 160)
        XCTAssertEqual(info.height, 96)
        XCTAssertFalse(info.videoCodecFourCC.isEmpty)
        XCTAssertFalse(info.audioCodecFourCC.isEmpty)
        XCTAssertGreaterThan(info.durationSeconds, 0.5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        #else
        throw XCTSkip("Pan.xcframework not linked")
        #endif
    }

    // MARK: - Synthetic Media Generators (Self-Contained, Zero Network)

    static func writeSyntheticH264Video(to url: URL, durationSeconds: Double) async throws {
        try? FileManager.default.removeItem(at: url)
        let width = 160
        let height = 96
        let fps: Int32 = 15
        let totalFrames = max(1, Int((durationSeconds * Double(fps)).rounded()))

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 250_000,
                AVVideoMaxKeyFrameIntervalKey: 15
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? MediaKitError.writerFailed("Synthetic H.264 startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let queue = DispatchQueue(label: "ld.wiring.synth.video.\(UUID().uuidString)", qos: .utility)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            final class Cursor: @unchecked Sendable {
                var index = 0
                var finished = false
            }
            let cursor = Cursor()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData && !cursor.finished {
                    if cursor.index >= totalFrames {
                        cursor.finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    var pixelBuffer: CVPixelBuffer?
                    if let pool = adaptor.pixelBufferPool {
                        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
                    } else {
                        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
                    }
                    if let pb = pixelBuffer {
                        CVPixelBufferLockBaseAddress(pb, [])
                        if let base = CVPixelBufferGetBaseAddress(pb) {
                            memset(base, Int32((cursor.index * 19) % 255), CVPixelBufferGetBytesPerRow(pb) * height)
                        }
                        CVPixelBufferUnlockBaseAddress(pb, [])
                        _ = adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(cursor.index), timescale: fps))
                    }
                    cursor.index += 1
                }
            }
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? MediaKitError.writerFailed("Synthetic H.264 write failed")
        }
    }

    private static func writeSyntheticAACAudio(to url: URL, durationSeconds: Double) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let sampleRate: Double = 44_100
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? MediaKitError.writerFailed("Synthetic AAC startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let totalSamples = Int((sampleRate * durationSeconds).rounded())
        let chunkFrames = 1024
        let queue = DispatchQueue(label: "ld.wiring.synth.audio.\(UUID().uuidString)", qos: .utility)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            final class Cursor: @unchecked Sendable {
                var written = 0
                var finished = false
            }
            let cursor = Cursor()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData && !cursor.finished {
                    if cursor.written >= totalSamples {
                        cursor.finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    let count = min(chunkFrames, totalSamples - cursor.written)
                    if let sb = Self.makeStereoPCMSampleBuffer(
                        startSample: cursor.written,
                        frameCount: count,
                        sampleRate: sampleRate
                    ) {
                        _ = input.append(sb)
                    }
                    cursor.written += count
                }
            }
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? MediaKitError.writerFailed("Synthetic AAC write failed")
        }
    }

    private static func makeStereoPCMSampleBuffer(
        startSample: Int,
        frameCount: Int,
        sampleRate: Double
    ) -> CMSampleBuffer? {
        let channels: UInt32 = 2
        let bytesPerFrame = UInt32(MemoryLayout<Int16>.size) * channels
        var samples = [Int16](repeating: 0, count: frameCount * Int(channels))
        for i in 0..<frameCount {
            let t = Double(startSample + i) / sampleRate
            let val = Int16(sin(2.0 * .pi * 440.0 * t) * 8000.0)
            samples[i * 2] = val
            samples[i * 2 + 1] = val
        }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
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
        ) == noErr, let formatDesc else { return nil }

        let byteLength = samples.count * MemoryLayout<Int16>.size
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLength,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else { return nil }

        let copyStatus = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteLength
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
        ) == noErr else { return nil }
        return sampleBuffer
    }
}
