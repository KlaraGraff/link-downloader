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

    /// Regression test for #40:
    /// After an app restart, Python's in-memory `_infos` cache is empty and `download(key, index)`
    /// returns `key_error`. `LiveDownloadQueue` must silently re-parse `sourceURL`, re-match the
    /// saved quality by `savedTag`/`optionResolution`, persist the refreshed key/index, and resume
    /// the existing `.part`/`.part.vdstate` files in `work/<taskID>/`.
    func testRestartResumeReparsesOnKeyErrorMatchesOptionAndResumesPartFile() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-P0-40-Resume-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let taskID = "restart-resume-task"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // Seed existing partial download artifacts that MUST be preserved & resumed across re-parse.
        let partURL = workDir.appendingPathComponent("video.mp4.part", isDirectory: false)
        let stateURL = workDir.appendingPathComponent("video.mp4.part.vdstate", isDirectory: false)
        let partialPrefix = Data("existing-part-prefix-".utf8)
        try partialPrefix.write(to: partURL)
        try VDStateFile.write(
            VDStateFile.Snapshot(
                total: 100,
                segments: [VDStateFile.Segment(start: 0, end: 100, done: Int64(partialPrefix.count))]
            ),
            to: stateURL
        )

        // Persist a task from a previous process session (optionIndex was 0, tag "1080P", resolution 1080).
        let seeded = DownloadTaskRecord(
            id: taskID,
            title: "重启续传测试视频",
            platform: "B站",
            optionLabel: "1080P · MP4",
            status: .running,
            mediaKey: "BiliBili:BVStaleKey",
            sourceURL: "https://www.bilibili.com/video/BV40Resume",
            optionIndex: 0,
            savedTag: "1080P",
            workDirectory: workDir.path,
            downloadedBytes: Int64(partialPrefix.count),
            totalBytes: 100,
            optionResolution: 1080
        )
        try await store.upsertTask(seeded)

        // Verify `optionResolution` persisted via GRDB v2 migration.
        let fetchedOpt = try await store.fetchTask(id: taskID)
        let fetched = try XCTUnwrap(fetchedOpt)
        XCTAssertEqual(fetched.optionResolution, 1080)
        XCTAssertEqual(fetched.sourceURL, "https://www.bilibili.com/video/BV40Resume")
        XCTAssertEqual(fetched.savedTag, "1080P")

        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let mediaSaver = NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend())
        let library = FakeLibrary()
        let notifier = RecordingNotifier()
        let runtime = ColdRestartMockRuntime(
            expectedURL: "https://www.bilibili.com/video/BV40Resume",
            refreshedKey: "BiliBili:BVRefreshedKey"
        )

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: LiveProgressStore(),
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

        // Simulate app relaunch: `.running` resets to `.paused`.
        await queue.recoverAfterLaunch()
        let recovered = await queue.tasks().first(where: { $0.id == taskID })
        XCTAssertEqual(recovered?.status, .paused)

        // User taps Resume -> hits KeyError -> silently re-parses -> matches index 1 (1080P) -> resumes `.part`.
        await queue.resume(taskID: taskID, bypassMeteredGuard: false)

        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == taskID })?.status == .done
        }

        let parseCalls = await runtime.parseURLs
        XCTAssertEqual(parseCalls, ["https://www.bilibili.com/video/BV40Resume"])

        let downloadAttempts = await runtime.downloadAttempts
        XCTAssertEqual(downloadAttempts.count, 2, "First attempt should hit key_error, second should succeed after re-parse")
        XCTAssertEqual(downloadAttempts[0].key, "BiliBili:BVStaleKey")
        XCTAssertEqual(downloadAttempts[0].index, 0)
        XCTAssertEqual(downloadAttempts[1].key, "BiliBili:BVRefreshedKey")
        XCTAssertEqual(downloadAttempts[1].index, 1, "Must re-match 1080P at its new index (1) instead of stale index 0 (4K)")
        XCTAssertTrue(downloadAttempts[1].sawExistingPartFile, "Existing .part/.vdstate in workDir must remain intact for resume")

        let finalTasks = await queue.tasks()
        let finalRecord = try XCTUnwrap(finalTasks.first(where: { $0.id == taskID }))
        XCTAssertEqual(finalRecord.status, .done)
        XCTAssertEqual(finalRecord.mediaKey, "BiliBili:BVRefreshedKey")
        XCTAssertEqual(finalRecord.optionIndex, 1)
        XCTAssertEqual(finalRecord.optionResolution, 1080)

        let savedURL = try XCTUnwrap(finalRecord.savedURI.flatMap(URL.init(string:)))
        let savedData = try Data(contentsOf: savedURL)
        XCTAssertEqual(String(data: savedData, encoding: .utf8), "existing-part-prefix-resumed-tail")
    }

    func testRestartResumeOptionMatchingPriority() {
        let options = [
            MediaOption(id: 0, label: "4K · H.265 · MP4", container: "mp4", tag: "4K", resolution: 2160),
            MediaOption(id: 1, label: "1080P · H.265 · MP4", container: "mp4", tag: "1080P", resolution: 1080),
            MediaOption(id: 2, label: "1080P · H.264 · MP4", container: "mp4", tag: "1080P", resolution: 1080),
            MediaOption(id: 3, label: "720P · H.264 · MP4", container: "mp4", tag: "720P", resolution: 720)
        ]

        // Exact tag + label tie-breaker picks index 2 even when fallbackIndex was 0.
        XCTAssertEqual(
            LiveDownloadQueue.matchOptionIndex(
                in: options,
                savedTag: "1080P",
                optionLabel: "1080P · H.264 · MP4",
                optionResolution: 1080,
                fallbackIndex: 0
            ),
            2
        )

        // Exact resolution match when tag changed (e.g. localized label update).
        XCTAssertEqual(
            LiveDownloadQueue.matchOptionIndex(
                in: options,
                savedTag: "高清",
                optionLabel: "旧标签",
                optionResolution: 720,
                fallbackIndex: 0
            ),
            3
        )

        // Nearest resolution fallback when exact resolution is no longer offered.
        XCTAssertEqual(
            LiveDownloadQueue.matchOptionIndex(
                in: options,
                savedTag: "1440P",
                optionLabel: "1440P",
                optionResolution: 1440,
                fallbackIndex: 0
            ),
            1
        )

        // Clamped index fallback when no metadata matches.
        XCTAssertEqual(
            LiveDownloadQueue.matchOptionIndex(
                in: options,
                savedTag: nil,
                optionLabel: "未知",
                optionResolution: nil,
                fallbackIndex: 99
            ),
            3
        )
    }

    func testStateMachinePreservesWorkDirectoryOnAllFailures() {
        XCTAssertTrue(DownloadStateMachine.preservesWorkDirectory(on: .failed, failedDuringDownload: true))
        XCTAssertTrue(DownloadStateMachine.preservesWorkDirectory(on: .failed, failedDuringDownload: false))
        XCTAssertTrue(DownloadStateMachine.preservesWorkDirectory(on: .paused, failedDuringDownload: false))
        XCTAssertFalse(DownloadStateMachine.preservesWorkDirectory(on: .done, failedDuringDownload: false))
        XCTAssertFalse(DownloadStateMachine.preservesWorkDirectory(on: .cancelled, failedDuringDownload: false))

        XCTAssertTrue(DownloadStatus.merging.isPostProcessing)
        XCTAssertTrue(DownloadStatus.converting.isPostProcessing)
        XCTAssertTrue(DownloadStatus.burning.isPostProcessing)
        XCTAssertTrue(DownloadStatus.saving.isPostProcessing)
        XCTAssertFalse(DownloadStatus.running.isPostProcessing)
        XCTAssertFalse(DownloadStatus.finishing.isPostProcessing)
        XCTAssertFalse(DownloadStatus.paused.isPostProcessing)
    }

    func testMergeFailurePreservesSourceStreamsClearsPartialMergedAndRetrySkipsRedownload() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-MergeFail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let runtime = SkipExistingDualStreamRuntime()
        let mergeAttempts = ActorBox<Int>(0)

        let postProcessor = MediaPostProcessor(
            merge: { videoURL, audioURL, outputURL, onProgress in
                await mergeAttempts.mutate { $0 += 1 }
                let attempt = await mergeAttempts.value
                XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
                if attempt == 1 {
                    try Data("partial-corrupt-merged".utf8).write(to: outputURL)
                    throw NSError(domain: "MergeTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "模拟合并写入失败"])
                }
                try Data("valid-merged-mp4-bytes".utf8).write(to: outputURL)
                onProgress(1.0)
                return outputURL
            }
        )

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

        let media = ParsedMedia(
            id: "merge-fail-1",
            key: "BiliBili:BVMergeFail",
            title: "合并失败保留源流测试",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVMergeFail",
            options: [MediaOption(id: 0, label: "4K", container: "mp4", tag: "4K", streamCount: 2)]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        let workDir = paths.workDirectory(forTaskID: task.id)

        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .failed
        }

        // Source streams MUST remain intact; partial merged.mp4 MUST be cleaned up.
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("video.mp4").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("audio.m4a").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("merged.mp4").path))

        // Retry skips re-downloading existing streams and merges cleanly.
        await queue.retry(taskID: task.id)
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .done
        }

        let freshDownloads = await runtime.freshDownloadCount
        let skippedDownloads = await runtime.skippedExistingCount
        let totalMerges = await mergeAttempts.value
        XCTAssertEqual(freshDownloads, 1, "Should download streams only once")
        XCTAssertEqual(skippedDownloads, 1, "Retry should skip re-downloading preserved streams")
        XCTAssertEqual(totalMerges, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.path))
    }

    func testMergeCancellationWhenPausingTransitionsToPausedAndPreservesWorkDir() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-MergePause-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let notifier = RecordingNotifier()
        let runtime = SkipExistingDualStreamRuntime()
        let mergeStarted = ActorBox<Bool>(false)

        let postProcessor = MediaPostProcessor(
            merge: { _, _, outputURL, _ in
                try Data("half-written".utf8).write(to: outputURL)
                await mergeStarted.mutate { $0 = true }
                // Wait until cancelled (simulating MediaKitError.cancelled mapped to CancellationError).
                for _ in 0..<250 {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                return outputURL
            }
        )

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
            notifier: notifier
        )

        let media = ParsedMedia(
            id: "merge-pause-1",
            key: "BiliBili:BVMergePause",
            title: "合并暂停测试",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVMergePause",
            options: [MediaOption(id: 0, label: "4K", container: "mp4", tag: "4K", streamCount: 2)]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        let workDir = paths.workDirectory(forTaskID: task.id)

        try await waitUntil(timeout: 5.0) {
            let started = await mergeStarted.value
            let status = await queue.tasks().first(where: { $0.id == task.id })?.status
            return started && status == .merging
        }

        await queue.pause(taskID: task.id, reason: .backgroundSuspended)
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .paused
        }

        let paused = await queue.tasks().first(where: { $0.id == task.id })
        XCTAssertEqual(paused?.status, .paused, "Cancelled merge during pause must become .paused, never .failed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("video.mp4").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("audio.m4a").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("merged.mp4").path))
        let failedNotifs = await notifier.failedTaskIDs
        XCTAssertTrue(failedNotifs.isEmpty)
    }

    func testSuspendForBackgroundHandoffReturnsFalseDuringMergingWithoutCancelling() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-HandoffMerge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let runtime = SkipExistingDualStreamRuntime()
        let mergeStarted = ActorBox<Bool>(false)
        let allowMergeFinish = ActorBox<Bool>(false)
        let mergeCancelled = ActorBox<Bool>(false)

        let postProcessor = MediaPostProcessor(
            merge: { _, _, outputURL, onProgress in
                await mergeStarted.mutate { $0 = true }
                for _ in 0..<250 {
                    if Task.isCancelled {
                        await mergeCancelled.mutate { $0 = true }
                        throw CancellationError()
                    }
                    if await allowMergeFinish.value {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                try Data("completed-merged-mp4".utf8).write(to: outputURL)
                onProgress(1.0)
                return outputURL
            }
        )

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

        let media = ParsedMedia(
            id: "handoff-merge-1",
            key: "BiliBili:BVHandoffMerge",
            title: "后台交接不误杀合并",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVHandoffMerge",
            options: [MediaOption(id: 0, label: "4K", container: "mp4", tag: "4K", streamCount: 2)]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())

        try await waitUntil(timeout: 5.0) {
            let started = await mergeStarted.value
            let status = await queue.tasks().first(where: { $0.id == task.id })?.status
            return started && status == .merging
        }

        let eligible = await queue.suspendForBackgroundHandoff(taskID: task.id)
        XCTAssertFalse(eligible, "suspendForBackgroundHandoff must return false during .merging")

        let wasCancelled = await mergeCancelled.value
        XCTAssertFalse(wasCancelled, "suspendForBackgroundHandoff must not cancel active merge")
        let statusDuringMerge = await queue.tasks().first(where: { $0.id == task.id })?.status
        XCTAssertEqual(statusDuringMerge, .merging)

        await allowMergeFinish.mutate { $0 = true }
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .done
        }
    }

    func testMergeDiskSpacePreflightFailsWithClearErrorAndPreservesSourceStreams() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-DiskCheck-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let runtime = SkipExistingDualStreamRuntime(videoSize: 1_000, audioSize: 500)
        let mergeCalls = ActorBox<Int>(0)

        final class SpaceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int64
            init(_ value: Int64) { self.value = value }
            func get() -> Int64 { lock.withLock { value } }
            func set(_ next: Int64) { lock.withLock { value = next } }
        }
        // Combined stream size = 1,500 B -> required = ceil(1500 * 1.15) = 1,725 B.
        XCTAssertEqual(LiveDownloadQueue.requiredMergeBytes(videoSize: 1_000, audioSize: 500), 1_725)
        let availableSpace = SpaceBox(1_700)

        let postProcessor = MediaPostProcessor(
            merge: { _, _, outputURL, onProgress in
                await mergeCalls.mutate { $0 += 1 }
                try Data("merged-after-freeing-space".utf8).write(to: outputURL)
                onProgress(1.0)
                return outputURL
            }
        )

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
            notifier: NoopNotifier(),
            availableDiskSpace: { _ in availableSpace.get() }
        )

        let media = ParsedMedia(
            id: "disk-preflight-1",
            key: "BiliBili:BVDisk",
            title: "磁盘预检测试",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVDisk",
            options: [MediaOption(id: 0, label: "4K", container: "mp4", tag: "4K", streamCount: 2)]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        let workDir = paths.workDirectory(forTaskID: task.id)

        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .failed
        }

        let failedRecord = await queue.tasks().first(where: { $0.id == task.id })
        XCTAssertTrue(failedRecord?.errorMessage?.contains("存储空间不足") == true)
        let callsBeforeRetry = await mergeCalls.value
        XCTAssertEqual(callsBeforeRetry, 0, "Merge must not run when disk space preflight fails")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("video.mp4").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("audio.m4a").path))

        // After freeing space, retry skips re-downloading and completes merge.
        availableSpace.set(10_000)
        await queue.retry(taskID: task.id)
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .done
        }
        let freshDownloads = await runtime.freshDownloadCount
        let skippedDownloads = await runtime.skippedExistingCount
        let callsAfterRetry = await mergeCalls.value
        XCTAssertEqual(freshDownloads, 1)
        XCTAssertEqual(skippedDownloads, 1)
        XCTAssertEqual(callsAfterRetry, 1)
    }

    func testSaveFailureDeletesConsumedSourcesPreservesMergedAndRetrySkipsDownloadAndMerge() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-SaveRetry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .photos))
        let runtime = SkipExistingDualStreamRuntime()
        let mergeCalls = ActorBox<Int>(0)

        let baseSaver = NativeMediaSaver(
            paths: paths,
            photoLibrary: StubPhotoBackend(),
            playabilityChecker: { _ in true }
        )
        let spySaver = FailOnceMediaSaver(inner: baseSaver)

        let postProcessor = MediaPostProcessor(
            merge: { _, _, outputURL, onProgress in
                await mergeCalls.mutate { $0 += 1 }
                try Data("complete-merged-video-data".utf8).write(to: outputURL)
                onProgress(1.0)
                return outputURL
            }
        )

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: LiveProgressStore(),
            pythonRuntime: runtime,
            mediaSaver: spySaver,
            library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: postProcessor,
            notifier: NoopNotifier()
        )

        let media = ParsedMedia(
            id: "save-retry-1",
            key: "BiliBili:BVSaveRetry",
            title: "保存失败保留成品重试测试",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVSaveRetry",
            options: [MediaOption(id: 0, label: "4K", container: "mp4", tag: "4K", streamCount: 2)]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        let workDir = paths.workDirectory(forTaskID: task.id)

        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .failed
        }

        // Consumed source streams MUST have been deleted BEFORE `saveVideo` was called (3x -> 2x peak disk),
        // while `merged.mp4` MUST remain on disk after `.photos` save failure for zero-remerge retry.
        let sawSourcesDeleted = await spySaver.sawSourceStreamsDeletedBeforeFirstSave
        XCTAssertTrue(sawSourcesDeleted, "Original video/audio streams must be deleted before mediaSaver.saveVideo")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("video.mp4").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("audio.m4a").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("merged.mp4").path))

        // Retry jumps straight to `.saving` without re-downloading or re-merging.
        await queue.retry(taskID: task.id)
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .done
        }

        let totalDownloads = await runtime.totalDownloadCalls
        let totalMerges = await mergeCalls.value
        let totalSaves = await spySaver.saveVideoCalls
        XCTAssertEqual(totalDownloads, 1, "Retry with verified merged.mp4 must not re-invoke Python download")
        XCTAssertEqual(totalMerges, 1, "Retry with verified merged.mp4 must not re-run merge")
        XCTAssertEqual(totalSaves, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.path))
    }

    func testMergeProgressPreservesDownloadedAndTotalBytesAndThrottlesUpdates() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-MergeProg-\(UUID().uuidString)", isDirectory: true)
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
        let runtime = SkipExistingDualStreamRuntime(videoSize: 2048, audioSize: 512)
        let spyNotifier = AuthorizationSpyNotifier()

        let expectedTotalBytes: Int64 = 2_760_000_000
        let observedDuringMerge = ActorBox<TaskProgress?>(nil)
        let mergeEntered = ActorBox<Bool>(false)
        let allowMergeFinish = ActorBox<Bool>(false)

        let postProcessor = MediaPostProcessor(
            merge: { _, _, outputURL, onProgress in
                await mergeEntered.mutate { $0 = true }
                // Emit a burst of updates within <5ms; throttle should pass first (0.42) and suppress rapid duplicates.
                onProgress(0.42)
                onProgress(0.43)
                onProgress(0.44)
                try? await Task.sleep(nanoseconds: 60_000_000)
                let snap = await progressStore.snapshot()
                let entry = snap.values.first
                await observedDuringMerge.mutate { $0 = entry }
                while !(await allowMergeFinish.value) {
                    try? await Task.sleep(nanoseconds: 15_000_000)
                }
                try Data("merged-video-bytes".utf8).write(to: outputURL)
                onProgress(1.0)
                return outputURL
            }
        )

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: progressStore,
            pythonRuntime: runtime,
            mediaSaver: mediaSaver,
            library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: postProcessor,
            notifier: spyNotifier
        )

        let media = ParsedMedia(
            id: "merge-prog-1",
            key: "BiliBili:BVMergeProg",
            title: "2.76GB 合并进度测试",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVMergeProg",
            options: [MediaOption(id: 0, label: "4K", container: "mp4", sizeBytes: expectedTotalBytes, tag: "4K", streamCount: 2)]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())

        try await waitUntil(timeout: 5.0) {
            await observedDuringMerge.value != nil
        }

        let observedProgress = await observedDuringMerge.value
        let mergeProgress = try XCTUnwrap(observedProgress)
        XCTAssertEqual(mergeProgress.stageLabel, "合并音视频")
        XCTAssertEqual(mergeProgress.fractionCompleted, 0.42, accuracy: 0.001)
        XCTAssertGreaterThan(mergeProgress.downloadedBytes, 0, "Merge progress must never reset downloadedBytes to 0 B")
        XCTAssertEqual(mergeProgress.downloadedBytes, 2560)
        XCTAssertEqual(mergeProgress.totalBytes, expectedTotalBytes, "Merge progress must preserve totalBytes")

        await allowMergeFinish.mutate { $0 = true }
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .done
        }
    }

    func testNotificationAuthorizationRequestedOnlyForLongOrMergingTasksNeverAtLaunch() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-NotifAuth-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let prefsStore = FakePreferencesStore(initial: AppPreferences(saveDestination: .files))
        let mediaSaver = NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend())
        let runtime = ControllableDownloadRuntime(delayNanoseconds: 10_000_000)
        let spyNotifier = AuthorizationSpyNotifier()

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: LiveProgressStore(),
            pythonRuntime: runtime,
            mediaSaver: mediaSaver,
            library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: .passthrough,
            notifier: spyNotifier
        )

        // 1. Launch recovery must NEVER ask for notification permission.
        await queue.recoverAfterLaunch()
        try? await Task.sleep(nanoseconds: 50_000_000)
        let afterLaunch = await spyNotifier.authorizationRequestCount
        XCTAssertEqual(afterLaunch, 0, "App launch recovery must never request notification permission")

        // 2. Small single-stream download (5 MB, 30 s) must NOT prompt for notifications.
        let smallMedia = ParsedMedia(
            id: "small-1",
            key: "BiliBili:BVSmall",
            title: "短视频",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVSmall",
            durationSeconds: 30,
            options: [MediaOption(id: 0, label: "720P", container: "mp4", sizeBytes: 5 * 1024 * 1024, tag: "720P", streamCount: 1)]
        )
        let smallTask = try await queue.enqueue(media: smallMedia, optionIndex: 0, flags: DownloadFlags())
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == smallTask.id })?.status == .done
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let afterSmall = await spyNotifier.authorizationRequestCount
        XCTAssertEqual(afterSmall, 0, "Short single-stream download should not trigger notification prompt")

        // 3. Large or dual-stream (merging) download triggers notification authorization once.
        let largeMergingMedia = ParsedMedia(
            id: "large-1",
            key: "BiliBili:BVLarge",
            title: "4K 双流长视频",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVLarge",
            durationSeconds: 3600,
            options: [MediaOption(id: 0, label: "4K", container: "mp4", sizeBytes: 2_760_000_000, tag: "4K", streamCount: 2)]
        )
        let largeTask = try await queue.enqueue(media: largeMergingMedia, optionIndex: 0, flags: DownloadFlags())
        try await waitUntil(timeout: 5.0) {
            await spyNotifier.authorizationRequestCount == 1
        }
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == largeTask.id })?.status == .done
        }

        // 4. Subsequent large enqueue does not spam notification requests.
        let secondLarge = try await queue.enqueue(media: largeMergingMedia, optionIndex: 0, flags: DownloadFlags())
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == secondLarge.id })?.status == .done
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let finalAuthCount = await spyNotifier.authorizationRequestCount
        XCTAssertEqual(finalAuthCount, 1)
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

private actor ColdRestartMockRuntime: PythonRuntime {
    struct DownloadAttempt: Sendable {
        let key: String
        let index: Int
        let sawExistingPartFile: Bool
    }

    let expectedURL: String
    let refreshedKey: String
    private var knownKeys: Set<String> = []
    private(set) var parseURLs: [String] = []
    private(set) var downloadAttempts: [DownloadAttempt] = []

    init(expectedURL: String, refreshedKey: String) {
        self.expectedURL = expectedURL
        self.refreshedKey = refreshedKey
    }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        switch function {
        case PythonBridgeFunction.parse:
            let url = (args["url"] as? String) ?? ""
            parseURLs.append(url)
            guard url == expectedURL else {
                return "{\"ok\":true,\"data\":{\"error\":\"链接无效\"}}"
            }
            knownKeys.insert(refreshedKey)
            let payload: [String: Any] = [
                "ok": true,
                "data": [
                    "key": refreshedKey,
                    "url": url,
                    "title": "重启续传测试视频",
                    "platform": "B站",
                    "options": [
                        ["label": "4K · MP4", "tag": "4K", "kind": "video", "res": 2160, "size": 400, "streams": 1],
                        ["label": "1080P · MP4", "tag": "1080P", "kind": "video", "res": 1080, "size": 100, "streams": 1],
                        ["label": "720P · MP4", "tag": "720P", "kind": "video", "res": 720, "size": 50, "streams": 1]
                    ]
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return String(data: data, encoding: .utf8)!

        case PythonBridgeFunction.download:
            let key = (args["key"] as? String) ?? ""
            let index = (args["index"] as? Int) ?? 0
            let outDir = (args["out_dir"] as? String) ?? NSTemporaryDirectory()
            let workDir = URL(fileURLWithPath: outDir, isDirectory: true)
            let partURL = workDir.appendingPathComponent("video.mp4.part", isDirectory: false)
            let stateURL = workDir.appendingPathComponent("video.mp4.part.vdstate", isDirectory: false)
            let hasPart = FileManager.default.fileExists(atPath: partURL.path)
                && FileManager.default.fileExists(atPath: stateURL.path)
            downloadAttempts.append(DownloadAttempt(key: key, index: index, sawExistingPartFile: hasPart))

            guard knownKeys.contains(key) else {
                // Exact wire envelope produced by ios_bridge.dispatch when android_bridge._infos[key] raises KeyError.
                return "{\"ok\":false,\"code\":\"key_error\",\"error\":\"'\(key)'\"}"
            }

            let prefix = (try? Data(contentsOf: partURL)) ?? Data()
            let completed = prefix + Data("resumed-tail".utf8)
            let finalURL = workDir.appendingPathComponent("video.mp4", isDirectory: false)
            try completed.write(to: finalURL)
            try? FileManager.default.removeItem(at: partURL)
            try? FileManager.default.removeItem(at: stateURL)

            let payload: [String: Any] = [
                "ok": true,
                "data": [
                    "files": [finalURL.path],
                    "subs": [],
                    "title": "重启续传测试视频",
                    "tag": "1080P",
                    "index": index,
                    "ext": "mp4"
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return String(data: data, encoding: .utf8)!

        default:
            return "{\"ok\":true,\"data\":{}}"
        }
    }
}

private actor SkipExistingDualStreamRuntime: PythonRuntime {
    let videoSize: Int
    let audioSize: Int
    private(set) var totalDownloadCalls = 0
    private(set) var freshDownloadCount = 0
    private(set) var skippedExistingCount = 0

    init(videoSize: Int = 64, audioSize: Int = 32) {
        self.videoSize = videoSize
        self.audioSize = audioSize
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
        totalDownloadCalls += 1
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        let outDir = (args["out_dir"] as? String) ?? NSTemporaryDirectory()
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        let vURL = URL(fileURLWithPath: outDir).appendingPathComponent("video.mp4", isDirectory: false)
        let aURL = URL(fileURLWithPath: outDir).appendingPathComponent("audio.m4a", isDirectory: false)

        // Mirror `android_bridge.py:1193`: skip downloading if final stream files already exist.
        if FileManager.default.fileExists(atPath: vURL.path),
           FileManager.default.fileExists(atPath: aURL.path) {
            skippedExistingCount += 1
        } else {
            freshDownloadCount += 1
            try Data(repeating: 0x11, count: videoSize).write(to: vURL)
            try Data(repeating: 0x22, count: audioSize).write(to: aURL)
        }

        let payload: [String: Any] = [
            "ok": true,
            "data": [
                "files": [vURL.path, aURL.path],
                "subs": [],
                "title": "双流测试视频",
                "tag": "4K",
                "index": 0,
                "ext": "mp4"
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return String(data: data, encoding: .utf8)!
    }
}

private actor FailOnceMediaSaver: MediaSaver {
    private let inner: NativeMediaSaver
    private(set) var saveVideoCalls = 0
    private(set) var sawSourceStreamsDeletedBeforeFirstSave = false

    init(inner: NativeMediaSaver) {
        self.inner = inner
    }

    nonisolated func safeFilename(_ rawTitle: String, maxLength: Int) -> String {
        inner.safeFilename(rawTitle, maxLength: maxLength)
    }

    func saveVideo(
        fileURL: URL,
        suggestedFilename: String,
        destination: SaveDestination
    ) async throws -> SavedMediaResult {
        saveVideoCalls += 1
        let workDir = fileURL.deletingLastPathComponent()
        if saveVideoCalls == 1 {
            let videoGone = !FileManager.default.fileExists(atPath: workDir.appendingPathComponent("video.mp4").path)
            let audioGone = !FileManager.default.fileExists(atPath: workDir.appendingPathComponent("audio.m4a").path)
            let mergedPresent = FileManager.default.fileExists(atPath: fileURL.path)
            sawSourceStreamsDeletedBeforeFirstSave = videoGone && audioGone && mergedPresent
            throw MediaSaverError.photoLibraryPermissionDenied
        }
        return try await inner.saveVideo(
            fileURL: fileURL,
            suggestedFilename: suggestedFilename,
            destination: destination
        )
    }

    func saveGallery(
        files: [URL],
        livePhotoPairs: [LivePhotoPairPath],
        albumTitle: String?
    ) async throws -> SavedMediaResult {
        try await inner.saveGallery(files: files, livePhotoPairs: livePhotoPairs, albumTitle: albumTitle)
    }

    func saveExtra(fileURL: URL, category: ExtraFileCategory, filename: String) async throws -> URL {
        try await inner.saveExtra(fileURL: fileURL, category: category, filename: filename)
    }

    func resolveAsset(savedURI: String) async -> ResolvedMediaAsset {
        await inner.resolveAsset(savedURI: savedURI)
    }
}

private actor AuthorizationSpyNotifier: NotificationDelivering {
    private(set) var authorizationRequestCount: Int = 0

    func requestAuthorizationIfNeeded() async {
        authorizationRequestCount += 1
    }

    func notifyDownloadCompleted(taskID: String, title: String, tag: String, savedWhere: String) async {}
    func notifyDownloadFailed(taskID: String, title: String, error: String) async {}
    func notifyBackgroundPaused(pausedCount: Int) async {}
    func notifyMeteredPaused(pausedCount: Int, remainingBytes: Int64) async {}
    func cancelMeteredNotification() async {}
}
