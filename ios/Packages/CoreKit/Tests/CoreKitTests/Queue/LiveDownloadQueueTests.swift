import XCTest
@testable import CoreKit

final class LiveDownloadQueueTests: XCTestCase {
    func testConcurrencyLimitRespectsMaxConcurrentDownloads() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-Conc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(maxConcurrentDownloads: 2, saveDestination: .files))
        let mediaSaver = NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend())
        let library = FakeLibrary()
        let notifier = RecordingNotifier()
        let runtime = ControllableDownloadRuntime(delayNanoseconds: 120_000_000)

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: progressStore,
            pythonRuntime: runtime,
            mediaSaver: mediaSaver,
            library: library,
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: .passthrough,
            notifier: notifier
        )

        var enqueuedIDs: [String] = []
        for idx in 1...4 {
            let media = ParsedMedia(
                id: "m-\(idx)",
                key: "BiliBili:BV\(idx)",
                title: "并发测试视频 \(idx)",
                platform: "B站",
                sourceURL: "https://www.bilibili.com/video/BV\(idx)",
                options: [MediaOption(id: 0, label: "1080P", container: "mp4", sizeBytes: 1024, tag: "1080P")]
            )
            let record = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
            enqueuedIDs.append(record.id)
        }

        // Wait for all 4 tasks to reach `.done`.
        try await waitUntil(timeout: 5.0) {
            let all = await queue.tasks()
            return all.count == 4 && all.allSatisfy { $0.status == .done }
        }

        let peak = await runtime.peakConcurrentDownloads
        XCTAssertLessThanOrEqual(peak, 2, "Queue must never exceed concurrency cap of 2")
        XCTAssertEqual(peak, 2, "Queue should utilize both concurrency slots")

        let completedNotifs = await notifier.completedTaskIDs
        XCTAssertEqual(Set(completedNotifs), Set(enqueuedIDs))

        // Work directories must be cleaned up after completion.
        for id in enqueuedIDs {
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.workDirectory(forTaskID: id).path))
        }
    }

    func testDualStreamMergeSubtitlesCoverAndHistoryOrchestration() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-Full-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let mediaSaver = NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend())
        let library = FakeLibrary()
        let notifier = RecordingNotifier()
        let runtime = DualStreamMockRuntime()

        let mergedFlag = ActorBox<Bool>(false)
        let postProcessor = MediaPostProcessor(
            merge: { videoURL, audioURL, outputURL, onProgress in
                await mergedFlag.mutate { $0 = true }
                XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
                onProgress(0.5)
                try Data("merged-mp4-bytes".utf8).write(to: outputURL)
                onProgress(1.0)
                return outputURL
            }
        )

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: progressStore,
            pythonRuntime: runtime,
            mediaSaver: mediaSaver,
            library: library,
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: postProcessor,
            notifier: notifier
        )

        let media = ParsedMedia(
            id: "dual-1",
            key: "YouTube:abc123",
            title: "视频:含非法/字符?",
            platform: "YouTube",
            sourceURL: "https://youtu.be/abc123",
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P", streamCount: 2)]
        )
        let task = try await queue.enqueue(
            media: media,
            optionIndex: 0,
            flags: DownloadFlags(subtitles: true, cover: true)
        )

        try await waitUntil(timeout: 5.0) {
            let current = await queue.tasks().first { $0.id == task.id }
            return current?.status == .done
        }

        let didMerge = await mergedFlag.value
        XCTAssertTrue(didMerge)

        let finalTasks = await queue.tasks()
        let finalRecord = try XCTUnwrap(finalTasks.first { $0.id == task.id })
        XCTAssertEqual(finalRecord.status, .done)
        XCTAssertNotNil(finalRecord.savedURI)

        // Verify history record was added.
        let history = await library.recentDownloads(limit: 10)
        XCTAssertEqual(history.count, 1)

        // Verify subtitle and cover saved into Documents/链接解析下载器/{字幕,封面}/.
        let subFiles = try FileManager.default.contentsOfDirectory(atPath: paths.documentsCategoryDir(.subtitles).path)
        XCTAssertEqual(subFiles.count, 1)
        let coverFiles = try FileManager.default.contentsOfDirectory(atPath: paths.documentsCategoryDir(.covers).path)
        XCTAssertEqual(coverFiles.count, 1)

        // Work directory removed after `.done`.
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.workDirectory(forTaskID: task.id).path))
    }

    func testFinishingPhaseCannotBeCancelled() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-Finish-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let mediaSaver = NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend())
        let slowLibrary = SlowHistoryLibrary(delayNanoseconds: 200_000_000)
        let runtime = ControllableDownloadRuntime(delayNanoseconds: 10_000_000)

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: progressStore,
            pythonRuntime: runtime,
            mediaSaver: mediaSaver,
            library: slowLibrary,
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: .passthrough,
            notifier: NoopNotifier()
        )

        let media = ParsedMedia(
            id: "fin-1",
            key: "BiliBili:BVFin",
            title: "不可取消测试",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVFin",
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P")]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())

        // Wait until task enters `.finishing`.
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .finishing
        }

        // Attempt to cancel and pause during `.finishing` -> MUST be ignored!
        await queue.cancel(taskID: task.id)
        await queue.pause(taskID: task.id, reason: .user)

        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .done
        }
        let finalTask = await queue.tasks().first(where: { $0.id == task.id })
        XCTAssertEqual(finalTask?.status, .done)
    }

    func testPausePreservesWorkDirAndCancelDeletesWorkDir() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-Pause-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let runtime = GatedDownloadRuntime()

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: LiveProgressStore(),
            pythonRuntime: runtime,
            mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()),
            library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: .passthrough,
            notifier: NoopNotifier()
        )

        let media = ParsedMedia(
            id: "pause-1",
            key: "BiliBili:BVPause",
            title: "暂停恢复测试",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVPause",
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P")]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())

        try await waitUntil(timeout: 3.0) {
            await runtime.startedCount >= 1
        }

        // Pause while running -> work dir preserved.
        await queue.pause(taskID: task.id, reason: .user)
        try await waitUntil(timeout: 3.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .paused
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.workDirectory(forTaskID: task.id).path))

        // Cancel paused task -> work dir deleted.
        await queue.cancel(taskID: task.id)
        let cancelled = await queue.tasks().first(where: { $0.id == task.id })
        XCTAssertEqual(cancelled?.status, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.workDirectory(forTaskID: task.id).path))
    }

    func testMeteredNetGuardPausesAndResumesOnWiFi() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-Net-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let netGuard = LiveNetGuard(policy: .ask, initialState: .cellular, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let runtime = ControllableDownloadRuntime(delayNanoseconds: 20_000_000)

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: LiveProgressStore(),
            pythonRuntime: runtime,
            mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()),
            library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: .passthrough,
            notifier: NoopNotifier()
        )

        let media = ParsedMedia(
            id: "net-1",
            key: "BiliBili:BVNet",
            title: "流量保护测试",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVNet",
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P")]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())

        // Immediately held on cellular under `.ask`.
        try await waitUntil(timeout: 3.0) {
            let rec = await queue.tasks().first(where: { $0.id == task.id })
            return rec?.status == .paused && rec?.heldByNetwork == true
        }

        // Switching back to Wi-Fi automatically resumes and finishes the task.
        await netGuard.simulatePathState(.wifi)
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .done
        }
    }

    func testTSRemuxAndRecoverAfterLaunch() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-TS-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        // Seed an interrupted task from a prior app session.
        try await store.upsertTask(DownloadTaskRecord(
            id: "interrupted-prior",
            title: "上次中断的任务",
            platform: "B站",
            optionLabel: "1080P",
            status: .running,
            workDirectory: paths.workDirectory(forTaskID: "interrupted-prior").path
        ))

        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let remuxCalled = ActorBox<Bool>(false)
        let postProcessor = MediaPostProcessor(
            isMPEGTS: { $0.pathExtension.lowercased() == "ts" },
            remuxTS: { inputURL, outputURL in
                await remuxCalled.mutate { $0 = true }
                XCTAssertTrue(FileManager.default.fileExists(atPath: inputURL.path))
                try Data("remuxed-mp4".utf8).write(to: outputURL)
                return outputURL
            }
        )
        let runtime = TSStreamMockRuntime()

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: LiveProgressStore(),
            pythonRuntime: runtime,
            mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()),
            library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: postProcessor,
            notifier: NoopNotifier()
        )

        await queue.recoverAfterLaunch()
        let recovered = await queue.tasks().first { $0.id == "interrupted-prior" }
        XCTAssertEqual(recovered?.status, .paused)

        let media = ParsedMedia(
            id: "ts-1",
            key: "HLS:stream1",
            title: "HLS 视频",
            platform: "通用",
            sourceURL: "https://example.com/hls.m3u8",
            options: [MediaOption(id: 0, label: "720P", container: "ts", tag: "720P")]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .done
        }
        let didRemux = await remuxCalled.value
        XCTAssertTrue(didRemux)
    }

    private func waitUntil(timeout: TimeInterval, condition: @escaping () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for condition after \(timeout)s")
    }
}

// MARK: - Queue Test Doubles

struct StubPhotoBackend: PhotoLibraryBackend {
    func saveVideo(at fileURL: URL) async throws -> String { "stub-video-\(UUID().uuidString)" }
    func saveImage(at fileURL: URL) async throws -> String { "stub-image-\(UUID().uuidString)" }
    func assetExists(localIdentifier: String) async -> Bool { !localIdentifier.isEmpty }
}

private actor ControllableDownloadRuntime: PythonRuntime {
    let delayNanoseconds: UInt64
    private var activeCount = 0
    private(set) var peakConcurrentDownloads = 0

    init(delayNanoseconds: UInt64) {
        self.delayNanoseconds = delayNanoseconds
    }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        guard function == PythonBridgeFunction.download else {
            return "{\"ok\":true,\"data\":{}}"
        }
        activeCount += 1
        peakConcurrentDownloads = max(peakConcurrentDownloads, activeCount)
        defer { activeCount -= 1 }

        try? await Task.sleep(nanoseconds: delayNanoseconds)

        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        let outDir = (args["out_dir"] as? String) ?? NSTemporaryDirectory()
        let filePath = URL(fileURLWithPath: outDir).appendingPathComponent("video.mp4").path
        try Data("mp4-content".utf8).write(to: URL(fileURLWithPath: filePath))

        let payload: [String: Any] = [
            "ok": true,
            "data": [
                "files": [filePath],
                "subs": [],
                "title": "视频",
                "tag": "1080P",
                "index": 0,
                "fallback": "",
                "ext": "mp4"
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return String(data: data, encoding: .utf8)!
    }
}

private actor DualStreamMockRuntime: PythonRuntime {
    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        let outDir = (args["out_dir"] as? String) ?? NSTemporaryDirectory()
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        if function == PythonBridgeFunction.download {
            let vPath = URL(fileURLWithPath: outDir).appendingPathComponent("v.mp4").path
            let aPath = URL(fileURLWithPath: outDir).appendingPathComponent("a.m4a").path
            let subPath = URL(fileURLWithPath: outDir).appendingPathComponent("subs.zh.srt").path
            try Data("video-stream".utf8).write(to: URL(fileURLWithPath: vPath))
            try Data("audio-stream".utf8).write(to: URL(fileURLWithPath: aPath))
            try Data("1\n00:00:00,000 --> 00:00:01,000\n你好\n".utf8).write(to: URL(fileURLWithPath: subPath))

            let payload: [String: Any] = [
                "ok": true,
                "data": [
                    "files": [vPath, aPath],
                    "subs": [["path": subPath, "lang": "zh-CN", "ext": "srt"]],
                    "title": "视频:含非法/字符?",
                    "tag": "1080P",
                    "index": 0,
                    "fallback": "",
                    "ext": "mp4"
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return String(data: data, encoding: .utf8)!
        }

        if function == PythonBridgeFunction.cover {
            let cPath = URL(fileURLWithPath: outDir).appendingPathComponent("cover.jpg").path
            try Data("jpeg-cover-bytes".utf8).write(to: URL(fileURLWithPath: cPath))
            let payload: [String: Any] = ["ok": true, "data": ["path": cPath, "ext": "jpg"]]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return String(data: data, encoding: .utf8)!
        }

        return "{\"ok\":true,\"data\":{}}"
    }
}

private actor TSStreamMockRuntime: PythonRuntime {
    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        let outDir = (args["out_dir"] as? String) ?? NSTemporaryDirectory()
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let tsPath = URL(fileURLWithPath: outDir).appendingPathComponent("stream.ts").path
        var tsBytes = Data(repeating: 0, count: 564)
        tsBytes[0] = 0x47
        tsBytes[188] = 0x47
        tsBytes[376] = 0x47
        try tsBytes.write(to: URL(fileURLWithPath: tsPath))
        let payload: [String: Any] = [
            "ok": true,
            "data": [
                "files": [tsPath],
                "subs": [],
                "title": "HLS 视频",
                "tag": "720P",
                "index": 0,
                "fallback": "",
                "ext": "ts"
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return String(data: data, encoding: .utf8)!
    }
}

private actor GatedDownloadRuntime: PythonRuntime {
    private(set) var startedCount = 0
    private var cancelledIDs: Set<String> = []

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func cancelTask(taskID: String) async {
        cancelledIDs.insert(taskID)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        guard function == PythonBridgeFunction.download else {
            return "{\"ok\":true,\"data\":{}}"
        }
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        let taskID = (args["task_id"] as? String) ?? ""
        let outDir = (args["out_dir"] as? String) ?? NSTemporaryDirectory()
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let partPath = URL(fileURLWithPath: outDir).appendingPathComponent("partial.part")
        try Data("partial".utf8).write(to: partPath)

        startedCount += 1
        for _ in 0..<200 {
            if cancelledIDs.contains(taskID) || Task.isCancelled {
                return "{\"ok\":true,\"data\":{\"error\":\"已取消\",\"cancelled\":true}}"
            }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return "{\"ok\":true,\"data\":{\"error\":\"timeout\"}}"
    }
}

private actor SlowHistoryLibrary: Library {
    let delayNanoseconds: UInt64
    private let inner = FakeLibrary()

    init(delayNanoseconds: UInt64) { self.delayNanoseconds = delayNanoseconds }

    func recentDownloads(limit: Int) async -> [HistoryItem] { await inner.recentDownloads(limit: limit) }
    func searchHistory(query: String, sectionID: Int64?) async -> [HistoryItem] { await inner.searchHistory(query: query, sectionID: sectionID) }
    func recordDownload(mediaKey: String, optionIndex: Int, savedURI: String, sizeBytes: Int64, qualitySuffix: String) async throws {
        try? await Task.sleep(nanoseconds: delayNanoseconds)
        try await inner.recordDownload(mediaKey: mediaKey, optionIndex: optionIndex, savedURI: savedURI, sizeBytes: sizeBytes, qualitySuffix: qualitySuffix)
    }
    func historyDetails(id: Int64, mediaInfoJSON: String, locationLabel: String) async throws -> [HistoryDetailRow] {
        try await inner.historyDetails(id: id, mediaInfoJSON: mediaInfoJSON, locationLabel: locationLabel)
    }
    func renameHistory(id: Int64, title: String) async throws { try await inner.renameHistory(id: id, title: title) }
    func moveHistory(id: Int64, sectionID: Int64?) async throws { try await inner.moveHistory(id: id, sectionID: sectionID) }
    func deleteHistory(id: Int64) async throws { try await inner.deleteHistory(id: id) }
    func clearHistory() async throws { try await inner.clearHistory() }
    func addParseRecord(kind: SectionKind, parseKey: String, title: String, platform: String, uploader: String, sourceURL: String, summaryInfo: String, count: Int, sizeBytes: Int64) async throws -> Int64 {
        try await inner.addParseRecord(kind: kind, parseKey: parseKey, title: title, platform: platform, uploader: uploader, sourceURL: sourceURL, summaryInfo: summaryInfo, count: count, sizeBytes: sizeBytes)
    }
    func listParseRecords(query: String, kind: SectionKind?, sectionID: Int64?, limit: Int) async -> [ParseRecord] {
        await inner.listParseRecords(query: query, kind: kind, sectionID: sectionID, limit: limit)
    }
    func parseCounts() async -> ParseRecordCounts { await inner.parseCounts() }
    func renameParseRecord(id: Int64, title: String) async throws { try await inner.renameParseRecord(id: id, title: title) }
    func moveParseRecord(id: Int64, sectionID: Int64?) async throws { try await inner.moveParseRecord(id: id, sectionID: sectionID) }
    func deleteParseRecord(id: Int64) async throws { try await inner.deleteParseRecord(id: id) }
    func clearParseRecords(kind: SectionKind?) async throws { try await inner.clearParseRecords(kind: kind) }
    func sections() async -> [LibrarySection] { await inner.sections() }
    func createSection(name: String, iconName: String, kind: SectionKind) async throws -> Int64 { try await inner.createSection(name: name, iconName: iconName, kind: kind) }
    func updateSection(id: Int64, name: String, iconName: String) async throws { try await inner.updateSection(id: id, name: name, iconName: iconName) }
    func setSectionHidden(id: Int64, hidden: Bool) async throws { try await inner.setSectionHidden(id: id, hidden: hidden) }
    func deleteSection(id: Int64) async throws -> Bool { try await inner.deleteSection(id: id) }
}
