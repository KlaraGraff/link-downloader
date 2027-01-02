import XCTest
@testable import CoreKit

final class LiveDownloadQueueTests: XCTestCase {
    func testRelaunchAfterPhotoCommitBeforeCompletionReusesPlaceholderOnSaveAgain() async throws {
        try await exerciseRestoredPhotosChoices(hasPlaceholder: true)
    }

    func testRestoredPhotosChoiceConfirmsOrRetriesOnlyUnresolvedItem() async throws {
        try await exerciseRestoredPhotosChoices(hasPlaceholder: false)
    }

    func testUnavailableFetchAfterRelaunchRequiresApprovalThenSavesOnce() async throws {
        try await exerciseRestoredPhotosChoices(hasPlaceholder: true, unavailable: true)
    }

    func testPicturePostKeepsItsNoteAndNamesWhatWasSaved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let note = "1 张图片保留原图，压缩后没有更小或无法安全转换"
        let queue = LiveDownloadQueue(store: try GRDBDownloadStore(paths: paths), progressStore: LiveProgressStore(),
            pythonRuntime: PhotoChoiceRuntime(gallery: true, note: note), mediaSaver: FakeMediaSaver(), library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
            preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .photos)),
            paths: paths, notifier: NoopNotifier())
        let media = ParsedMedia(id: "test", key: "parse:1", videoKey: "Fixture:A", title: "A", platform: "Fixture",
            sourceURL: "https://example.invalid/A", options: [MediaOption(id: 0, label: "图片", container: "jpg", kind: .gallery)])
        _ = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        try await waitUntil(timeout: 5) { await queue.tasks().first?.status == .done }
        let done = await queue.tasks().first
        XCTAssertEqual(done?.note, note)

        let files = ["a.jpg", "b.mp4", "c.heic"].map { URL(fileURLWithPath: $0) }
        XCTAssertEqual(LiveDownloadQueue.gallerySummary(files: files, livePhotos: 3), "2 张图片、3 张实况照片、1 段实况视频")
        XCTAssertEqual(LiveDownloadQueue.gallerySummary(files: [files[1]], livePhotos: 0), "1 段实况视频")
        let outputs = [1, 2].map { SavedOutput(uri: "photos://\($0)", role: .image, format: "mp4", number: $0) }
        XCTAssertEqual(LiveDownloadQueue.numbered(outputs, [3, 7]).map(\.number), [3, 7])
        XCTAssertEqual(LiveDownloadQueue.numbered(outputs, []), outputs)
    }

    func testOnlyTheSoundOfAPicturePostCanBeClipped() {
        let options = [MediaOptionKind.video, .gallery, .audio].enumerated().map {
            MediaOption(id: $0.offset, label: "", container: "", kind: $0.element)
        }
        func clippable(_ pictures: [GalleryImageItem]) -> [Bool] {
            let media = ParsedMedia(id: "g", key: "g", title: "t", platform: "", sourceURL: "", options: options, galleryImages: pictures)
            return options.map(media.canClip)
        }
        XCTAssertEqual(clippable([GalleryImageItem(index: 1, thumbnailURL: "", isLivePhoto: false, originalURL: "")]), [false, false, true])
        XCTAssertEqual(clippable([]), [true, false, true])
    }

    func testPhotoWithMusicBecomesAVideoBeforeTheMerge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        for canMake in [true, false] {
            let processor = MediaPostProcessor(merge: { video, audio, output, _ in
                XCTAssertEqual([video.lastPathComponent, audio.lastPathComponent], ["photo-movie.mp4", "b.m4a"])
                try Data("merged".utf8).write(to: output)
                return output
            }, photoMovie: canMake ? { photo, audio, output, _ in
                XCTAssertEqual([photo.lastPathComponent, audio.lastPathComponent], ["a.jpg", "b.m4a"])
                try Data("silent".utf8).write(to: output)
                return output
            } : nil)
            let queue = LiveDownloadQueue(store: FakeDownloadStore(), progressStore: LiveProgressStore(),
                pythonRuntime: PhotoChoiceRuntime(gallery: false, photoMovie: true), mediaSaver: FakeMediaSaver(),
                library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .photos)),
                paths: paths, postProcessor: processor, notifier: NoopNotifier())
            let media = ParsedMedia(id: "test", key: "parse:1", videoKey: "Fixture:A", title: "A", platform: "Fixture",
                sourceURL: "https://example.invalid/A",
                options: [MediaOption(id: 0, label: "配乐视频", container: "mp4", streamCount: 2)])
            _ = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
            let end: DownloadStatus = canMake ? .done : .failed
            try await waitUntil(timeout: 5) { await queue.tasks().first?.status == end }
            let task = await queue.tasks().first
            XCTAssertEqual(task?.status, end)
            if !canMake { XCTAssertEqual(task?.errorMessage, "没有拿到完整的照片和配乐，请重新解析") }
        }
    }

    /// iOS takes the encoder away when the app leaves the screen.
    func testPhotoVideoInterruptedInTheBackgroundWaitsAndThenFinishes() async throws {
        actor Phone {
            var isAway = true
            var attempts = 0
            func begin() -> Bool { attempts += 1; return isAway }
            func comeBack() { isAway = false }
        }
        struct Interrupted: Error {}
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for userPauses in [false, true] {
            let phone = Phone()
            let processor = MediaPostProcessor(merge: { _, _, output, _ in
                try Data("merged".utf8).write(to: output)
                return output
            }, photoMovie: { _, _, output, _ in
                let retry = ForegroundRetry(pollInterval: .milliseconds(5)) { await phone.isAway }
                return try await retry.run(isInterruption: { $0 is Interrupted }) {
                    if await phone.begin() { throw Interrupted() }
                    try Data("silent".utf8).write(to: output)
                    return output
                }
            })
            let queue = LiveDownloadQueue(store: FakeDownloadStore(), progressStore: LiveProgressStore(),
                pythonRuntime: PhotoChoiceRuntime(gallery: false, photoMovie: true), mediaSaver: FakeMediaSaver(),
                library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .photos)),
                paths: StoragePaths.temporary(root: root), postProcessor: processor, notifier: NoopNotifier())
            let media = ParsedMedia(id: "test", key: "parse:1", videoKey: "Fixture:A", title: "A", platform: "Fixture",
                sourceURL: "https://example.invalid/A",
                options: [MediaOption(id: 0, label: "配乐视频", container: "mp4", streamCount: 2)])
            let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
            try await waitUntil(timeout: 5) { await phone.attempts == 1 }
            try await Task.sleep(for: .milliseconds(50))
            let waiting = await queue.tasks().first?.status
            XCTAssertEqual(waiting, .merging, "waits instead of failing")
            let attempts = await phone.attempts
            XCTAssertEqual(attempts, 1, "no work while the app is away")

            // The background time runs out. Coming back must be enough to go on.
            await queue.pause(taskID: task.id, reason: .backgroundSuspended)
            if userPauses {
                await queue.pause(taskID: task.id, reason: .user)
                try await waitUntil(timeout: 5) { await queue.tasks().first?.status == .paused }
                await phone.comeBack()
                await queue.resume(taskID: task.id)
            } else {
                try await Task.sleep(for: .milliseconds(50))
                await phone.comeBack()
            }
            try await waitUntil(timeout: 5) { await queue.tasks().first?.status == .done }
            let end = await queue.tasks().first
            XCTAssertEqual(end?.status, .done)
        }
    }

    func testForegroundRetryGivesUpOnRealErrorsAndAfterFiveInterruptions() async {
        actor Count { var value = 0; func add() { value += 1 } }
        struct Broken: Error {}
        for (interrupted, expected) in [(false, 1), (true, 5)] {
            let count = Count()
            do {
                _ = try await ForegroundRetry { false }.run(isInterruption: { _ in interrupted }) { () -> Int in
                    await count.add()
                    throw Broken()
                }
                XCTFail("must throw")
            } catch { XCTAssertTrue(error is Broken) }
            let value = await count.value
            XCTAssertEqual(value, expected)
        }
    }

    private func exerciseRestoredPhotosChoices(hasPlaceholder: Bool, unavailable: Bool = false) async throws {
        for gallery in [false, true] {
            for choice: PhotosSaveChoice? in [.alreadySaved, .saveAgain, nil] {
                if !hasPlaceholder && choice == nil { continue }
                if unavailable && choice != .saveAgain { continue }
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: root) }
                let paths = StoragePaths.temporary(root: root)
                let store = try GRDBDownloadStore(paths: paths)
                let runtime = PhotoChoiceRuntime(gallery: gallery)
                let backend = UncertainPhotos(hasPlaceholder: hasPlaceholder, unavailable: unavailable)
                func makeQueue() -> LiveDownloadQueue {
                    LiveDownloadQueue(store: store, progressStore: LiveProgressStore(), pythonRuntime: runtime,
                        mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: backend, playabilityChecker: { _ in true }),
                        library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
                        netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                        preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .photos)),
                        paths: paths, notifier: NoopNotifier())
                }
                let queue = makeQueue()
                let media = ParsedMedia(id: "test", key: "parse:1", videoKey: "Fixture:A", title: "A", platform: "Fixture",
                    sourceURL: "https://example.invalid/A", options: [MediaOption(id: 0, label: "720P", container: "mp4", tag: "720P")])
                let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
                try await waitUntil(timeout: 5) { await queue.tasks().first?.status == .failed }
                let restored = makeQueue()
                await restored.recoverAfterLaunch()
                let pending = await restored.tasks().first
                XCTAssertTrue(pending?.needsPhotoConfirmation == true)
                if unavailable {
                    let receipt = NativeMediaSaver.receiptDirectory(paths: paths, taskID: task.id)
                        .appendingPathComponent(gallery ? "file-1" : "primary")
                    let expected = gallery ? "pending:b.jpg" : "pending:b.mp4"
                    XCTAssertEqual(try String(contentsOf: receipt, encoding: .utf8), expected)
                    await restored.retry(taskID: task.id)
                    try await waitUntil(timeout: 5) { await restored.tasks().first?.needsPhotoConfirmation == true }
                    XCTAssertEqual(try String(contentsOf: receipt, encoding: .utf8), expected)
                }
                if let choice {
                    await restored.resolvePhotosSave(taskID: task.id, choice: choice)
                } else {
                    await restored.retry(taskID: task.id)
                }
                try await waitUntil(timeout: 5) { await restored.tasks().first?.status == .done }
                let done = await restored.tasks().first
                XCTAssertEqual(done?.status, .done)
                XCTAssertNil(done?.errorMessage)
                let calls = await backend.calls
                let original = gallery ? ["a.jpg", "b.jpg"] : ["b.mp4"]
                let retry = (!hasPlaceholder || unavailable) && choice == .saveAgain
                XCTAssertEqual(calls, retry ? original + original.suffix(1) : original)
                let checked = await backend.checked
                let verifiable = hasPlaceholder ? original : Array(original.dropLast())
                XCTAssertEqual(checked, choice == .alreadySaved ? [] : (unavailable ? original + original : verifiable))
                XCTAssertEqual(done?.needsPhotoConfirmation, false)
                XCTAssertEqual(done?.savedURI, choice == .alreadySaved ? nil : (gallery ? "photos://a.jpg" : "photos://b.mp4"))
            }
        }
    }

    func testSchedulerReservesSlotAcrossGuardAndRunningWrite() async throws {
        for blockGuard in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = StoragePaths(applicationSupport: root, documents: root, caches: root)
            let store = CountingDownloadStore(wrapping: try GRDBDownloadStore(paths: paths))
            let gate = QueueTestGate()
            if !blockGuard { await store.gateRunning(gate) }
            let runtime = ControllableDownloadRuntime(delayNanoseconds: 150_000_000)
            let queue = LiveDownloadQueue(
                store: store, progressStore: LiveProgressStore(), pythonRuntime: runtime,
                mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()),
                library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: GatedGuard(gate: blockGuard ? gate : nil), preferencesStore: FakePreferencesStore(),
                paths: paths, notifier: NoopNotifier(), maxConcurrentDownloads: 1
            )
            func enqueue(_ id: String) async throws -> DownloadTaskRecord {
                try await queue.enqueue(media: ParsedMedia(
                    id: id, key: id, title: id, platform: "test", sourceURL: "https://example.invalid/" + id,
                    options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P")]
                ), optionIndex: 0, flags: DownloadFlags())
            }
            let first = Task { try await enqueue("first") }
            try await waitUntil(timeout: 2) { await gate.waiting }
            let second = try await enqueue("second")
            XCTAssertEqual(second.status, .queued)
            let checks = await gate.calls
            XCTAssertEqual(checks, 1)
            await gate.release()
            _ = try await first.value
            try await waitUntil(timeout: 4) { await queue.tasks().allSatisfy { $0.status == .done } }
            let peak = await runtime.peakConcurrentDownloads
            XCTAssertEqual(peak, 1)
        }
    }

    func testRestoredPendingPhotoCommitTakesPriorityOverExpiredSelection() async throws {
        for (item, merged) in [("primary", false), ("primary", true), ("file-0", false), ("live-0", false)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = StoragePaths.temporary(root: root)
            let store = try GRDBDownloadStore(paths: paths)
            let work = paths.workDirectory(forTaskID: "A")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let source = work.appendingPathComponent(item == "primary" ? "video.mp4" : "photo.jpg")
            try Data([1]).write(to: source)
            if merged {
                let manifest: [String: Any] = [
                    "taskID": "A", "mediaKey": "Fixture:A", "sourceURL": "https://example.invalid/A",
                    "filename": source.lastPathComponent, "fileSizeBytes": 1, "title": "A", "tag": "360P",
                    "usedIndex": 0, "fileExtension": "mp4", "subs": [], "burnedDanmaku": false, "notes": []
                ]
                try JSONSerialization.data(withJSONObject: manifest).write(to: work.appendingPathComponent(".merged_ready.json"))
            }
            let directory = NativeMediaSaver.receiptDirectory(paths: paths, taskID: "A")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let intent = directory.appendingPathComponent(item)
            try Data().write(to: intent)
            try await store.upsertTask(DownloadTaskRecord(
                id: "A", title: "A", platform: "Fixture", optionLabel: "360P", status: .saving,
                mediaKey: "Fixture:A", sourceURL: "https://example.invalid/A", workDirectory: work.path
            ))
            let runtime = SelectionRuntime(response: "{}")
            let queue = LiveDownloadQueue(
                store: store, progressStore: LiveProgressStore(), pythonRuntime: runtime,
                mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend(), playabilityChecker: { _ in true }),
                library: FakeLibrary(),
                backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .photos)),
                paths: paths, notifier: NoopNotifier()
            )
            await queue.recoverAfterLaunch()
            for attempt in 0..<2 {
                if attempt == 0 { await queue.resume(taskID: "A") }
                else { await queue.retry(taskID: "A") }
                try await waitUntil(timeout: 5) { await queue.tasks().first?.status == .failed }
                let row = await queue.tasks().first
                XCTAssertEqual(row?.errorMessage, MediaSaverError.photoCommitUncertain.localizedDescription, item)
                XCTAssertNil(row?.savedURI)
                XCTAssertEqual(try Data(contentsOf: source), Data([1]))
                XCTAssertEqual(try Data(contentsOf: intent), Data())
            }
            let calls = await runtime.calls
            XCTAssertTrue(calls.isEmpty)
        }
    }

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
        XCTAssertEqual(coverFiles.count, 2)
        let descFile = try XCTUnwrap(coverFiles.first { $0.hasSuffix("[简介].txt") })
        let coverFile = try XCTUnwrap(coverFiles.first { $0.hasSuffix("[封面].jpg") })
        XCTAssertEqual(descFile.dropLast("[简介].txt".count), coverFile.dropLast("[封面].jpg".count))
        let descURL = paths.documentsCategoryDir(.covers).appendingPathComponent(descFile)
        XCTAssertEqual(try String(contentsOf: descURL, encoding: .utf8), "标题：视频\n\n简介：\n简介")

        // Work directory removed after `.done`.
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.workDirectory(forTaskID: task.id).path))
    }

    /// Regression: a merged Bilibili-style video saved to Photos must carry the title, not the temp `merged.mp4`
    /// (Photos then exported/shared it as "merged 2.mp4" and so on).
    func testMergedVideoSavedToPhotosIsNamedAfterTitle() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-MergedName-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let photos = RecordingPhotoBackend()
        let queue = LiveDownloadQueue(
            store: try GRDBDownloadStore(paths: paths),
            progressStore: LiveProgressStore(),
            pythonRuntime: DualStreamMockRuntime(),
            mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: photos, playabilityChecker: { _ in true }),
            library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
            preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .photos)),
            paths: paths,
            postProcessor: MediaPostProcessor(merge: { _, _, outputURL, _ in
                try Data("merged-mp4-bytes".utf8).write(to: outputURL)
                return outputURL
            }),
            notifier: RecordingNotifier()
        )
        let media = ParsedMedia(
            id: "bili-1",
            key: "Bilibili:BV1xx411c7mD",
            title: "【4K】这是一个测试视频：B站/音视频分离？| 第2集",
            platform: "哔哩哔哩",
            sourceURL: "https://www.bilibili.com/video/BV1xx411c7mD",
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P", streamCount: 2)]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first { $0.id == task.id }?.status == .done
        }

        let saved = await photos.saved
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.source, "merged.mp4", "merge still writes the temp file")
        // Title comes from the bridge response ("视频:含非法/字符?").
        XCTAssertEqual(saved.first?.originalFilename, "视频：含非法 字符？ [1080P].mp4")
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

        let receipts = NativeMediaSaver.receiptDirectory(paths: paths, taskID: task.id)
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
        // Pause while running -> work dir preserved.
        await queue.pause(taskID: task.id, reason: .user)
        try await waitUntil(timeout: 3.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .paused
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.workDirectory(forTaskID: task.id).path))

        let beforeCancel = await runtime.disposed
        XCTAssertTrue(beforeCancel.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipts.path))
        // Cancel paused task -> work dir deleted.
        await queue.cancel(taskID: task.id)
        let disposed = await runtime.disposed
        XCTAssertEqual(disposed, [task.id: task.workDirectory])
        let cancelled = await queue.tasks().first(where: { $0.id == task.id })
        XCTAssertEqual(cancelled?.status, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: receipts.path))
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

    func testWholeClipCannotSaveUntrimmedDownload() async throws {
        try await assertMissingExporterFails(clip: true)
    }

    func testExtractAudioCannotSaveOriginalVideo() async throws {
        try await assertMissingExporterFails(clip: false)
    }

    private func assertMissingExporterFails(clip: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths(applicationSupport: root.appendingPathComponent("support"),
                                 documents: root.appendingPathComponent("docs"), caches: root.appendingPathComponent("cache"))
        let queue = LiveDownloadQueue(
            store: try GRDBDownloadStore(paths: paths), progressStore: LiveProgressStore(),
            pythonRuntime: TSStreamMockRuntime(extractAudio: !clip),
            mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()),
            library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
            preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .files)),
            paths: paths, postProcessor: MediaPostProcessor(exportClip: { _, _, _, _, _ in nil }),
            notifier: NoopNotifier()
        )
        let media = ParsedMedia(id: "whole", key: "key", title: "HLS 视频", platform: "test",
                                sourceURL: "https://example.org/video", options: [])
        _ = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags(),
                                    clipRange: clip ? TimeRangeSeconds(start: 1, end: 2) : nil, pickedImageIndices: nil)
        try await waitUntil(timeout: 5) {
            let status = await queue.tasks().first?.status
            return status == .done || status == .failed
        }
        let result = await queue.tasks().first
        XCTAssertEqual(result?.status, .failed)
        XCTAssertNil(result?.savedURI)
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

    func testAnimatedImageBecomesAGIFWithAndWithoutASizeLimit() async throws {
        for limit in [nil, 0, 1_000_000] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = StoragePaths.temporary(root: root)
            let usedLimit = ActorBox<Int?>(nil)
            let queue = LiveDownloadQueue(
                store: try GRDBDownloadStore(paths: paths), progressStore: LiveProgressStore(),
                pythonRuntime: TSStreamMockRuntime(gif: limit),
                mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()),
                library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .files)),
                paths: paths,
                postProcessor: MediaPostProcessor(makeGIF: { _, output, maxBytes, _ in
                    await usedLimit.mutate { $0 = maxBytes }
                    try Data("GIF89a".utf8).write(to: output)
                    return (output, "")
                }),
                notifier: NoopNotifier()
            )
            let media = ParsedMedia(id: "gif", key: "key", title: "动图", platform: "test",
                                    sourceURL: "https://example.org/gif", options: [])
            _ = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
            try await waitUntil(timeout: 5) { await queue.tasks().first?.status == .done }
            let saved = await queue.tasks().first?.savedURI
            XCTAssertEqual(saved?.lowercased().hasSuffix(".gif"), limit != nil, "\(String(describing: limit)) \(saved ?? "")")
            let used = await usedLimit.value
            XCTAssertEqual(used, limit)
        }
    }

    /// iOS can move the container on an update: rows and manifests keep the old absolute paths.
    func testRemovingTaskKeepsFoldersThatAreNotItsOwn() async throws {
        let fm = FileManager.default
        for (id, folder) in [("A", "work/B"), ("A", "work"), ("A", "outside"), ("..", "work/.."), ("A", "work/A")] {
            let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            let paths = StoragePaths.temporary(root: root)
            let own = paths.workDirectory(forTaskID: "A")
            let other = paths.workDirectory(forTaskID: "B")
            let support = paths.workRootDir.deletingLastPathComponent()
            let outside = support.appendingPathComponent("outside", isDirectory: true)
            for directory in [own, other, outside] {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data("x".utf8).write(to: directory.appendingPathComponent("keep"))
            }
            let store = FakeDownloadStore(initialTasks: [DownloadTaskRecord(
                id: id, title: "A", platform: "Fixture", optionLabel: "360P", status: .failed,
                workDirectory: support.path + "/" + folder
            )])
            let queue = LiveDownloadQueue(
                store: store, progressStore: LiveProgressStore(), pythonRuntime: FakePythonRuntime(),
                mediaSaver: FakeMediaSaver(), library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                preferencesStore: FakePreferencesStore(), paths: paths, notifier: NoopNotifier()
            )
            await queue.recoverAfterLaunch()
            await queue.remove(taskID: id)

            let left = await queue.tasks()
            XCTAssertTrue(left.isEmpty, folder)
            for directory in [other, outside] {
                XCTAssertTrue(fm.fileExists(atPath: directory.appendingPathComponent("keep").path), "\(id) \(folder)")
            }
            // The last case is the normal one: the task's own folder still goes.
            XCTAssertEqual(fm.fileExists(atPath: own.path), folder != "work/A", "\(id) \(folder)")
        }
    }

    func testReadyTasksSurviveContainerMove() async throws {
        let fm = FileManager.default
        for gallery in [false, true] {
            let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: root) }
            let old = StoragePaths.temporary(root: root.appendingPathComponent("old"))
            let paths = StoragePaths.temporary(root: root.appendingPathComponent("new"))
            let oldWork = old.workDirectory(forTaskID: "A")
            let work = paths.workDirectory(forTaskID: "A")
            let neighbour = paths.workDirectory(forTaskID: "B")
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            try fm.createDirectory(at: neighbour, withIntermediateDirectories: true)
            for name in ["merged.mp4", "a.jpg", "s.srt", "d.xml"] {
                try Data(name.utf8).write(to: work.appendingPathComponent(name))
            }
            let manifest: [String: Any] = gallery ? [
                "taskID": "A", "mediaKey": "Fixture:A", "source": "https://example.invalid/A", "title": "A", "tag": "图",
                "index": 0, "count": 1, "files": [oldWork.appendingPathComponent("a.jpg").absoluteString], "pairs": []
            ] : [
                "ordinaryVideo": true, "taskID": "A", "mediaKey": "Fixture:A", "sourceURL": "https://example.invalid/A",
                "filename": "merged.mp4", "fileSizeBytes": 10, "title": "A", "tag": "360P", "usedIndex": 0,
                "fileExtension": "mp4", "burnedDanmaku": false, "notes": [],
                "subs": [["path": oldWork.appendingPathComponent("s.srt").path, "lang": "zh", "ext": "srt"]],
                "danmakuXMLPath": oldWork.appendingPathComponent("d.xml").path
            ]
            try JSONSerialization.data(withJSONObject: manifest)
                .write(to: work.appendingPathComponent(gallery ? ".gallery-save.json" : ".merged_ready.json"))

            let oldFile = old.documentsCategoryDir(.video).appendingPathComponent("完成.mp4")
            let store = try GRDBDownloadStore(paths: paths)
            try await store.upsertTask(DownloadTaskRecord(
                id: "A", title: "A", platform: "Fixture", optionLabel: "360P", status: .failed,
                mediaKey: "Fixture:A", sourceURL: "https://example.invalid/A", workDirectory: oldWork.path
            ))
            try await store.upsertTask(DownloadTaskRecord(
                id: "done", title: "完成", platform: "Fixture", optionLabel: "360P", status: .done,
                workDirectory: old.workDirectory(forTaskID: "done").path, savedURI: oldFile.absoluteString
            ))
            let queue = LiveDownloadQueue(
                store: store, progressStore: LiveProgressStore(), pythonRuntime: FakePythonRuntime(),
                mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()), library: FakeLibrary(),
                backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .files)),
                paths: paths, notifier: NoopNotifier()
            )
            await queue.recoverAfterLaunch()
            let finished = await queue.tasks().first { $0.id == "done" }
            XCTAssertEqual(finished?.savedURI.flatMap(URL.init(string:))?.path,
                           paths.documentsCategoryDir(.video).appendingPathComponent("完成.mp4").path)

            await queue.retry(taskID: "A")
            try await waitUntil(timeout: 5) {
                await queue.tasks().first { $0.id == "A" }?.status.isActive == false
            }
            let row = await queue.tasks().first { $0.id == "A" }
            XCTAssertEqual(row?.status, .done, row?.errorMessage ?? "")
            if !gallery {
                let video = try XCTUnwrap(row?.savedURI.flatMap(URL.init(string:)))
                XCTAssertEqual(try Data(contentsOf: video), Data("merged.mp4".utf8))
                for category in [ExtraFileCategory.subtitles, .danmaku] {
                    let extras = try? fm.contentsOfDirectory(atPath: paths.documentsCategoryDir(category).path)
                    XCTAssertEqual(extras?.count, 1, category.rawValue)
                }
            }
            // Only this task's own folder goes; nothing is written at the old place.
            XCTAssertFalse(fm.fileExists(atPath: work.path))
            XCTAssertTrue(fm.fileExists(atPath: neighbour.path))
            XCTAssertFalse(fm.fileExists(atPath: oldWork.path))
        }
    }

    func testRelaunchRejectsSameTitleReadyArtifactWithoutMatchingIdentity() async throws {
        for identity in [
            [:], ["taskID": "A", "mediaKey": "Fixture:B", "sourceURL": "https://example.invalid/A"],
            ["taskID": "A", "mediaKey": "Fixture:A", "sourceURL": "https://example.invalid/B"],
            ["taskID": "B", "mediaKey": "Fixture:A", "sourceURL": "https://example.invalid/A"]
        ] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = StoragePaths.temporary(root: root)
            let store = try GRDBDownloadStore(paths: paths)
            let work = paths.workDirectory(forTaskID: "A")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let merged = work.appendingPathComponent("merged.mp4")
            try Data("B".utf8).write(to: merged)
            var manifest: [String: Any] = [
                "filename": "merged.mp4", "fileSizeBytes": 1, "title": "Shared", "tag": "360P",
                "usedIndex": 0, "fileExtension": "mp4", "subs": [], "burnedDanmaku": false, "notes": []
            ]
            for (key, value) in identity { manifest[key] = value }
            let file = work.appendingPathComponent(".merged_ready.json")
            let bytes = try JSONSerialization.data(withJSONObject: manifest)
            try bytes.write(to: file)
            try await store.upsertTask(DownloadTaskRecord(
                id: "A", title: "Shared", platform: "Fixture", optionLabel: "360P", status: .failed,
                mediaKey: "Fixture:A", sourceURL: "https://example.invalid/A", workDirectory: work.path
            ))
            let queue = LiveDownloadQueue(
                store: store, progressStore: LiveProgressStore(), pythonRuntime: FakePythonRuntime(),
                mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()), library: FakeLibrary(),
                backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .files)),
                paths: paths, notifier: NoopNotifier()
            )
            await queue.recoverAfterLaunch()
            await queue.retry(taskID: "A")
            try await waitUntil(timeout: 5) { await queue.tasks().first?.status.isActive == false }
            let row = await queue.tasks().first
            XCTAssertEqual(row?.status, .failed)
            XCTAssertNil(row?.savedURI)
            XCTAssertEqual(try Data(contentsOf: merged), Data("B".utf8))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testRelaunchRefusesLegacyAndStableKeysBeforeDownloadOrClip() async throws {
        for clip in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = StoragePaths.temporary(root: root)
            let store = try GRDBDownloadStore(paths: paths)
            let work = paths.workDirectory(forTaskID: "A")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let part = work.appendingPathComponent("video.mp4.part")
            let state = work.appendingPathComponent("video.mp4.part.vdstate")
            try Data("partial-A".utf8).write(to: part)
            try Data("state-A".utf8).write(to: state)
            try await store.upsertTask(DownloadTaskRecord(
                id: "A", title: "A", platform: "Fixture", optionLabel: "360P", status: .running,
                mediaKey: clip ? "Fixture:A" : "parse:1", sourceURL: "https://example.invalid/A",
                clipRange: clip ? TimeRangeSeconds(start: 0, end: 1) : nil, workDirectory: work.path
            ))
            try await store.insertChunks([BackgroundChunkRecord(
                taskID: "A", streamIndex: 0, partFilePath: part.path, startOffset: 0, endOffset: 9
            )])
            let library = FakeLibrary()
            let runtime = SelectionRuntime(response: #"{"ok":true,"data":{"title":"B","video_key":"Fixture:B"}}"#)
            let bg = paths.backgroundChunksDirectory(forTaskID: "A")
            try FileManager.default.createDirectory(at: bg, withIntermediateDirectories: true)
            let plan = BackgroundHandoffPlanStore.planURL(paths: paths, taskID: "A")
            try Data("pending-plan".utf8).write(to: plan)
            let chunk = bg.appendingPathComponent("pending.bin")
            try Data("chunk".utf8).write(to: chunk)
            let transfer = LiveBackgroundTransfer(
                store: store, pythonRuntime: runtime, progressStore: LiveProgressStore(),
                netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                notifier: NoopNotifier(), paths: paths, sessionConfiguration: .ephemeral
            )
            let queue = LiveDownloadQueue(
                store: store, progressStore: LiveProgressStore(), pythonRuntime: runtime,
                mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()), library: library,
                backgroundTransfer: transfer,
                netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                preferencesStore: FakePreferencesStore(), paths: paths,
                postProcessor: MediaPostProcessor(exportClip: { _, _, _, _, _ in
                    XCTFail("Must not prepare a restored clip with a stale handle")
                    return nil
                }), notifier: NoopNotifier()
            )
            await queue.recoverAfterLaunch()
            await queue.resume(taskID: "A")
            // The queue shows the new status before the row is written, so wait for the row itself.
            try await waitUntil(timeout: 5) { (try? await store.fetchTask(id: "A"))?.status == .failed }
            let task = try await store.fetchTask(id: "A")
            XCTAssertTrue(task?.errorMessage?.contains("重新解析") == true)
            XCTAssertNil(task?.savedURI)
            let calls = await runtime.calls
            XCTAssertEqual(calls, [])
            let history = await library.recentDownloads(limit: 10)
            XCTAssertTrue(history.isEmpty)
            XCTAssertEqual(try Data(contentsOf: part), Data("partial-A".utf8))
            XCTAssertEqual(try Data(contentsOf: state), Data("state-A".utf8))
            let chunks = try await store.fetchChunks(taskID: "A", states: nil)
            XCTAssertEqual(chunks.map(\.state), [.pending])
            XCTAssertEqual(try Data(contentsOf: plan), Data("pending-plan".utf8))
            XCTAssertEqual(try Data(contentsOf: chunk), Data("chunk".utf8))
        }
    }

    func testPersistsStableIdentityAndRejectsExpiredOrForeignResponses() async throws {
        for response in [
            #"{"ok":false,"code":"key_error","error":"parse:1"}"#,
            #"{"ok":true,"data":{"error":"所选格式已失效，请重新解析"}}"#,
            #"{"ok":true,"data":{"title":"A","video_key":"Fixture:B"}}"#,
            #"{"ok":true,"data":{"title":"B","video_key":"Fixture:A"}}"#
        ] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = StoragePaths.temporary(root: root)
            let store = try GRDBDownloadStore(paths: paths)
            let runtime = SelectionRuntime(response: response)
            let library = FakeLibrary()
            let queue = LiveDownloadQueue(
                store: store, progressStore: LiveProgressStore(), pythonRuntime: runtime,
                mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()), library: library,
                backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
                preferencesStore: FakePreferencesStore(), paths: paths, notifier: NoopNotifier()
            )
            let media = PythonParseService.decodeMedia([
                "key": "ios:current:parse:1", "video_key": "Fixture:A", "title": "A",
                "url": "https://example.invalid/A", "options": [["label": "360P"]]
            ], fallbackURL: "")
            let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
            // The queue shows the new status before the row is written, so wait for the row itself.
            try await waitUntil(timeout: 5) { (try? await store.fetchTask(id: task.id))?.status == .failed }
            let row = try await store.fetchTask(id: task.id)
            XCTAssertEqual(row?.mediaKey, "Fixture:A")
            XCTAssertEqual(row?.sourceURL, "https://example.invalid/A")
            XCTAssertTrue(row?.errorMessage?.contains("重新解析") == true, response)
            XCTAssertNil(row?.savedURI)
            let calls = await runtime.calls
            XCTAssertEqual(calls, [PythonBridgeFunction.download])
            let history = await library.recentDownloads(limit: 10)
            XCTAssertTrue(history.isEmpty)
        }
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
        try await exerciseSaveRetry(failCheckpoint: false)
    }

    func testCheckpointFailureKeepsInputsThroughSubsequentSaveFailure() async throws {
        try await exerciseSaveRetry(failCheckpoint: true)
    }

    func testCheckpointRetryDoesNotRestartOriginalQualityAfterFallback() async throws {
        try await exerciseSaveRetry(failCheckpoint: true, fallback: true)
    }

    private func exerciseSaveRetry(failCheckpoint: Bool, fallback: Bool = false) async throws {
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
        let runtime = SkipExistingDualStreamRuntime(fallback: fallback)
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
                if failCheckpoint, await mergeCalls.value == 1 {
                    try FileManager.default.createDirectory(
                        at: outputURL.deletingLastPathComponent().appendingPathComponent(".merged_ready.json"),
                        withIntermediateDirectories: false
                    )
                }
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
            key: "ios:live:parse:1",
            videoKey: "BiliBili:BVSaveRetry",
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

        if failCheckpoint {
            let saves = await spySaver.saveVideoCalls
            XCTAssertEqual(saves, 0)
            for name in ["video.mp4", "audio.m4a"] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent(name).path))
            }
            guard saves == 0 else { return }
            try FileManager.default.removeItem(at: workDir.appendingPathComponent(".merged_ready.json"))
            await queue.retry(taskID: task.id)
            try await waitUntil(timeout: 5) {
                await queue.tasks().first(where: { $0.id == task.id })?.status == .failed
            }
        }

        // Consumed source streams MUST have been deleted BEFORE `saveVideo` was called (3x -> 2x peak disk),
        // while `merged.mp4` MUST remain on disk after `.photos` save failure for zero-remerge retry.
        let sawSourcesDeleted = await spySaver.sawSourceStreamsDeletedBeforeFirstSave
        XCTAssertTrue(sawSourcesDeleted, "Original video/audio streams must be deleted before mediaSaver.saveVideo")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("video.mp4").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("audio.m4a").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("merged.mp4").path))

        // A matching identity permits a save retry even in a new queue with no live parse handle.
        let restored = LiveDownloadQueue(
            store: store, progressStore: LiveProgressStore(), pythonRuntime: runtime,
            mediaSaver: spySaver, library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: netGuard, preferencesStore: prefsStore, paths: paths,
            postProcessor: postProcessor, notifier: NoopNotifier()
        )
        await restored.recoverAfterLaunch()
        await restored.retry(taskID: task.id)
        try await waitUntil(timeout: 5.0) {
            await restored.tasks().first(where: { $0.id == task.id })?.status == .done
        }

        let totalDownloads = await runtime.totalDownloadCalls
        let totalMerges = await mergeCalls.value
        let totalSaves = await spySaver.saveVideoCalls
        let fresh = await runtime.freshDownloadCount
        XCTAssertEqual(fresh, 1)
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

    func testBackgroundHandoffAndReclaimMultiRoundTripWithoutDoubleWriteOrOrphanChunks() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-BgRoundTrip-\(UUID().uuidString)", isDirectory: true)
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

        let totalSize = 64_000
        let stepSize = 16_000
        let fullPayload = Data((0..<totalSize).map { UInt8(($0 * 31 + 7) & 0xFF) })
        let mockURL = URL(string: "https://cdn.example.test/roundtrip-\(UUID().uuidString).mp4")!
        QueueRangeMockURLProtocol.register(url: mockURL, data: fullPayload, holdFromRequestIndex: 1)
        defer { QueueRangeMockURLProtocol.unregister(url: mockURL) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [QueueRangeMockURLProtocol.self]

        let runtime = RoundTripHandoffMockRuntime(
            fullPayload: fullPayload,
            stepBytes: stepSize,
            streamURL: mockURL,
            maxChunkBytes: Int64(stepSize)
        )
        let transfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: runtime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            paths: paths,
            sessionConfiguration: sessionConfig
        )
        let queue = LiveDownloadQueue(
            store: store,
            progressStore: progressStore,
            pythonRuntime: runtime,
            mediaSaver: mediaSaver,
            library: library,
            backgroundTransfer: transfer,
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: .passthrough,
            notifier: notifier
        )

        let media = ParsedMedia(
            id: "rt-1",
            key: "BiliBili:BVRT",
            title: "多轮前后台交接回归",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVRT",
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", sizeBytes: Int64(totalSize), tag: "1080P")]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        let workDir = paths.workDirectory(forTaskID: task.id)

        // Round 1 foreground: wait until Python writes [0, 16_000) and parks waiting for cancel.
        try await waitUntil(timeout: 5.0) {
            let starts = await runtime.downloadStartCount
            let firstOffset = await runtime.observedDoneOffsets.first
            return starts >= 1 && firstOffset == 0
        }

        // Round 1 background handoff: task stays active as `.backgroundDownloading`.
        await transfer.handleAppDidEnterBackground(activeTaskIDs: [task.id], isExpired: { false }) { id in
            await queue.pause(taskID: id, reason: .backgroundSuspended)
        }
        let afterRound1Handoff = await queue.tasks().first(where: { $0.id == task.id })
        XCTAssertEqual(afterRound1Handoff?.status, .backgroundDownloading)
        XCTAssertTrue(FileManager.default.fileExists(atPath: BackgroundHandoffPlanStore.planURL(paths: paths, taskID: task.id).path))

        // Wait for the first background slice [16_000, 32_000) to finish and flush to `.part`
        // while subsequent slices remain held in-flight.
        try await waitUntil(timeout: 5.0) {
            let completed = (try? await store.fetchChunks(taskID: task.id, states: [.completed])) ?? []
            return completed.contains { $0.startOffset == 16_000 && $0.localFilePath == nil }
        }

        // Return to foreground mid-transfer: reclaim cancels held slices, flushes completed chunk, clears bg_chunks.
        let reclaimedIDs = await transfer.reclaimAllToForeground()
        XCTAssertEqual(reclaimedIDs, [task.id])
        await queue.reclaimFromBackground(taskIDs: reclaimedIDs)

        let chunksAfterReclaim = try await store.fetchChunks(taskID: task.id, states: nil)
        XCTAssertTrue(chunksAfterReclaim.isEmpty, "Reclaiming to foreground must leave zero orphan bg_chunks")
        XCTAssertFalse(FileManager.default.fileExists(atPath: BackgroundHandoffPlanStore.planURL(paths: paths, taskID: task.id).path))

        // Foreground Python resumes from 32_000 (proving background slice was imported without double-write)
        // and advances [32_000, 48_000).
        try await waitUntil(timeout: 5.0) {
            await runtime.downloadStartCount >= 2
        }
        let offsets = await runtime.observedDoneOffsets
        XCTAssertEqual(offsets, [0, 32_000], "Second foreground download must start after the flushed background slice")

        // Round 2 background handoff: allow remaining slice [48_000, 64_000) to complete.
        QueueRangeMockURLProtocol.register(url: mockURL, data: fullPayload, holdFromRequestIndex: nil)
        await transfer.handleAppDidEnterBackground(activeTaskIDs: [task.id], isExpired: { false }) { id in
            await queue.pause(taskID: id, reason: .backgroundSuspended)
        }
        let afterRound2Handoff = await queue.tasks().first(where: { $0.id == task.id })
        XCTAssertEqual(afterRound2Handoff?.status, .backgroundDownloading)

        // Calling suspendForBackgroundHandoff again while already `.backgroundDownloading` returns false.
        let duplicateSuspend = await queue.suspendForBackgroundHandoff(taskID: task.id)
        XCTAssertFalse(duplicateSuspend)

        let round2Chunks = try await store.fetchChunks(taskID: task.id, states: nil)
        XCTAssertEqual(round2Chunks.count, 1, "Round 2 handoff must have only the remaining [48_000, 64_000) slice")
        XCTAssertEqual(round2Chunks.first?.startOffset, 48_000)
        XCTAssertEqual(round2Chunks.first?.endOffset, 64_000)

        try await waitUntil(timeout: 5.0) {
            let done = (try? await store.fetchChunks(taskID: task.id, states: [.completed])) ?? []
            return done.count == 1
        }

        // Simulate background URLSession finish wake -> small file completes inline.
        let completionFired = ActorBox<Bool>(false)
        await transfer.handleBackgroundSessionEvents(identifier: LiveBackgroundTransfer.defaultSessionIdentifier) {
            Task { await completionFired.mutate { $0 = true } }
        }
        transfer.handleBackgroundSessionFinished(identifier: LiveBackgroundTransfer.defaultSessionIdentifier)

        try await waitUntil(timeout: 10.0) {
            let fired = await completionFired.value
            let status = await queue.tasks().first(where: { $0.id == task.id })?.status
            return fired && status == .done
        }

        let finalTasks = await queue.tasks()
        let finalRecord = try XCTUnwrap(finalTasks.first(where: { $0.id == task.id }))
        let savedURL = try XCTUnwrap(finalRecord.savedURI.flatMap(URL.init(string:)))
        XCTAssertEqual(try Data(contentsOf: savedURL), fullPayload, "Final file must match payload bit-for-bit across multi-round handoffs")
        let remainingChunks = try await store.fetchChunks(taskID: task.id, states: nil)
        XCTAssertTrue(remainingChunks.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.path))
    }

    func testBackgroundDownloadingPauseCancelRemoveMeteredAndResumeInvokeCancelAndReclaim() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-BgControls-\(UUID().uuidString)", isDirectory: true)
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
        let spyTransfer = SpyQueueBackgroundTransfer()
        let notifier = RecordingNotifier()
        let runtime = ResumableGatedDownloadRuntime()

        let queue = LiveDownloadQueue(
            store: store,
            progressStore: progressStore,
            pythonRuntime: runtime,
            mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()),
            library: FakeLibrary(),
            backgroundTransfer: spyTransfer,
            netGuard: netGuard,
            preferencesStore: prefsStore,
            paths: paths,
            postProcessor: .passthrough,
            notifier: notifier
        )

        let media = ParsedMedia(
            id: "bg-ctrl-1",
            key: "BiliBili:BVCtrl1",
            title: "后台控制测试 1",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVCtrl1",
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", sizeBytes: 10_000, tag: "1080P")]
        )
        let task1 = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        let workDir1 = paths.workDirectory(forTaskID: task1.id)
        try await waitUntil(timeout: 5.0) {
            let starts = await runtime.startedCount
            let status = await queue.tasks().first(where: { $0.id == task1.id })?.status
            return starts >= 1 && status == .running
        }

        // Transition to `.backgroundDownloading` via suspendForBackgroundHandoff.
        let suspended = await queue.suspendForBackgroundHandoff(taskID: task1.id)
        XCTAssertTrue(suspended)
        let task1BgStatus = await queue.tasks().first(where: { $0.id == task1.id })?.status
        XCTAssertEqual(task1BgStatus, .backgroundDownloading)
        let duplicateSuspend1 = await queue.suspendForBackgroundHandoff(taskID: task1.id)
        XCTAssertFalse(duplicateSuspend1)

        // 1. User pause on `.backgroundDownloading` calls cancelAndReclaim(flushCompleted: true) -> `.paused`.
        await queue.pause(taskID: task1.id, reason: .user)
        let task1PausedStatus = await queue.tasks().first(where: { $0.id == task1.id })?.status
        XCTAssertEqual(task1PausedStatus, .paused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir1.path))
        let afterPauseCalls = await spyTransfer.cancelAndReclaimCalls
        XCTAssertEqual(afterPauseCalls.last, SpyQueueBackgroundTransfer.ReclaimCall(taskID: task1.id, flushCompleted: true, workDirExisted: true))

        // 2. Resume clears any residual background transfer with cancelAndReclaim(flushCompleted: true) before Python starts.
        await queue.resume(taskID: task1.id, bypassMeteredGuard: false)
        try await waitUntil(timeout: 5.0) {
            let starts = await runtime.startedCount
            let status = await queue.tasks().first(where: { $0.id == task1.id })?.status
            return starts >= 2 && status == .running
        }
        let afterResumeCalls = await spyTransfer.cancelAndReclaimCalls
        XCTAssertEqual(afterResumeCalls.count, 2)
        XCTAssertEqual(afterResumeCalls.last?.taskID, task1.id)
        XCTAssertEqual(afterResumeCalls.last?.flushCompleted, true)

        // 3. Metered `pauseAll` includes `.backgroundDownloading`.
        let suspendedAgain = await queue.suspendForBackgroundHandoff(taskID: task1.id)
        XCTAssertTrue(suspendedAgain)
        let task1BgAgain = await queue.tasks().first(where: { $0.id == task1.id })?.status
        XCTAssertEqual(task1BgAgain, .backgroundDownloading)
        await queue.pauseAll(reason: .meteredNetwork)
        let afterMetered = await queue.tasks().first(where: { $0.id == task1.id })
        XCTAssertEqual(afterMetered?.status, .paused)
        XCTAssertEqual(afterMetered?.heldByNetwork, true)
        let afterMeteredCalls = await spyTransfer.cancelAndReclaimCalls
        XCTAssertEqual(afterMeteredCalls.count, 3)
        XCTAssertEqual(afterMeteredCalls.last?.flushCompleted, true)

        // 4. `remove` on `.paused` calls cancelAndReclaim(flushCompleted: false) BEFORE deleting `workDir`.
        await spyTransfer.setWorkDirToCheck(workDir1, forTaskID: task1.id)
        await queue.remove(taskID: task1.id)
        let removedTask1 = await queue.tasks().first(where: { $0.id == task1.id })
        XCTAssertNil(removedTask1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir1.path))
        let afterRemoveCalls = await spyTransfer.cancelAndReclaimCalls
        XCTAssertEqual(afterRemoveCalls.last, SpyQueueBackgroundTransfer.ReclaimCall(taskID: task1.id, flushCompleted: false, workDirExisted: true))

        // 5. `cancel` on `.backgroundDownloading` calls cancelAndReclaim(flushCompleted: false) BEFORE deleting `workDir`.
        let task2 = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        let workDir2 = paths.workDirectory(forTaskID: task2.id)
        try await waitUntil(timeout: 5.0) {
            let starts = await runtime.startedCount
            let status = await queue.tasks().first(where: { $0.id == task2.id })?.status
            return starts >= 3 && status == .running
        }
        let suspended2 = await queue.suspendForBackgroundHandoff(taskID: task2.id)
        XCTAssertTrue(suspended2)
        let task2BgStatus = await queue.tasks().first(where: { $0.id == task2.id })?.status
        XCTAssertEqual(task2BgStatus, .backgroundDownloading)

        await spyTransfer.setWorkDirToCheck(workDir2, forTaskID: task2.id)
        await queue.cancel(taskID: task2.id)
        let task2CancelledStatus = await queue.tasks().first(where: { $0.id == task2.id })?.status
        XCTAssertEqual(task2CancelledStatus, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir2.path))
        let afterCancelCalls = await spyTransfer.cancelAndReclaimCalls
        XCTAssertEqual(afterCancelCalls.last, SpyQueueBackgroundTransfer.ReclaimCall(taskID: task2.id, flushCompleted: false, workDirExisted: true))

        // 6. `recoverAfterLaunch` calls `reclaimAllToForeground()`.
        await queue.recoverAfterLaunch()
        let reclaimAllCount = await spyTransfer.reclaimAllCallCount
        XCTAssertEqual(reclaimAllCount, 1)
    }

    func testBackgroundWakeInlineFinishesBelowThresholdAndDefersLargeMergeToForegroundReclaim() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-BgThreshold-\(UUID().uuidString)", isDirectory: true)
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
        let spyNotifier = BackgroundWakeSpyNotifier()
        let runtime = SkipExistingDualStreamRuntime(waitForHandoff: true)
        let mergeCount = ActorBox<Int>(0)

        let postProcessor = MediaPostProcessor(
            merge: { videoURL, _, outputURL, onProgress in
                await mergeCount.mutate { $0 += 1 }
                onProgress(0.5)
                try Data(contentsOf: videoURL).write(to: outputURL)
                onProgress(1.0)
                return outputURL
            }
        )

        // Inject 1 KB threshold so small (512 B) merges inline and large (4 KB) defers to foreground open.
        let thresholdBytes: Int64 = 1_024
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
            notifier: spyNotifier,
            maxInlineBackgroundFinishBytes: thresholdBytes
        )

        // Exercise a live handoff. A cold wake without live parse handles must stop before download.
        func handoff(_ key: String, videoBytes: Int, audioBytes: Int, total: Int64?) async throws -> String {
            let media = ParsedMedia(
                id: key, key: key, title: "双流测试视频", platform: "B站", sourceURL: "https://example.invalid/" + key,
                options: [MediaOption(id: 0, label: "4K", container: "mp4", sizeBytes: total, tag: "4K")]
            )
            let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
            let suspended = await queue.suspendForBackgroundHandoff(taskID: task.id)
            XCTAssertTrue(suspended)
            let work = paths.workDirectory(forTaskID: task.id)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try Data(repeating: 0xAA, count: videoBytes).write(to: work.appendingPathComponent("video.mp4"))
            try Data(repeating: 0xBB, count: audioBytes).write(to: work.appendingPathComponent("audio.m4a"))
            let bytes = Int64(videoBytes + audioBytes)
            let stream = BackgroundHandoffStreamMeta(streamIndex: 0, urlCandidates: [], partFilePath: work.path,
                                                      stateFilePath: "", totalBytes: bytes)
            try BackgroundHandoffPlanStore.save(BackgroundHandoffPlan(
                taskID: task.id, totalBytes: bytes, streams: [stream]
            ), paths: paths)
            _ = try await store.replaceChunks(taskID: task.id, with: [
                BackgroundChunkRecord(id: 0, taskID: task.id, streamIndex: 0, partFilePath: work.path,
                    startOffset: 0, endOffset: Int64(videoBytes + audioBytes), state: .reconciled)
            ])
            return task.id
        }
        let smallID = try await handoff("small", videoBytes: 384, audioBytes: 128, total: 512)
        let largeID = try await handoff("large", videoBytes: 3_072, audioBytes: 1_024, total: nil)
        let largeWorkDir = paths.workDirectory(forTaskID: largeID)
        await runtime.finishHandoff()

        // 1. Background wake for small task completes inline inside `resumeAfterBackgroundReconciliation`.
        await queue.resumeAfterBackgroundReconciliation(taskIDs: [smallID], waitForCompletion: true)
        let smallStatus = await queue.tasks().first(where: { $0.id == smallID })?.status
        XCTAssertEqual(smallStatus, .done)
        let mergesAfterSmall = await mergeCount.value
        XCTAssertEqual(mergesAfterSmall, 1)
        let readyAfterSmall = await spyNotifier.readyToMergeTaskIDs
        XCTAssertTrue(readyAfterSmall.isEmpty)

        for state in [BackgroundChunkState.failed, .completed] {
            let rows = [BackgroundChunkState.reconciled, state].enumerated().map { index, state in
                BackgroundChunkRecord(id: 0, taskID: largeID, streamIndex: index,
                    partFilePath: largeWorkDir.appendingPathComponent(String(index)).path,
                    startOffset: 0, endOffset: 1024, state: state)
            }
            _ = try await store.replaceChunks(taskID: largeID, with: rows)
            await queue.resumeAfterBackgroundReconciliation(taskIDs: [largeID], waitForCompletion: true)
            let premature = await spyNotifier.readyToMergeTaskIDs
            XCTAssertTrue(premature.isEmpty)
            let record = await queue.tasks().first { $0.id == largeID }
            XCTAssertEqual(record?.downloadedBytes, 0)
        }
        _ = try await store.replaceChunks(taskID: largeID, with: [
            BackgroundChunkRecord(id: 0, taskID: largeID, streamIndex: 0, partFilePath: largeWorkDir.path,
                startOffset: 0, endOffset: 4096, state: .reconciled)
        ])

        // 2. Background wake for large task MUST NOT merge inline; stays `.backgroundDownloading` + notifies user.
        await queue.resumeAfterBackgroundReconciliation(taskIDs: [largeID], waitForCompletion: true)
        let mergesAfterLargeWake = await mergeCount.value
        XCTAssertEqual(mergesAfterLargeWake, 1, "Large task (> threshold) must NOT invoke merge during background wake")

        let deferredTasks = await queue.tasks()
        let deferredLarge = try XCTUnwrap(deferredTasks.first(where: { $0.id == largeID }))
        XCTAssertEqual(deferredLarge.status, .backgroundDownloading)
        XCTAssertEqual(deferredLarge.note, "已下载完成，打开 App 即可快速合并保存")
        let progressSnap = await progressStore.snapshot()
        let largeProgress = try XCTUnwrap(progressSnap[LiveProgressStore.videoKey(for: largeID)])
        XCTAssertEqual(largeProgress.fractionCompleted, 1.0, accuracy: 0.0001)
        XCTAssertEqual(largeProgress.stageLabel, "已下载完成，打开 App 即可快速合并保存")
        let readyNotifs = await spyNotifier.readyToMergeTaskIDs
        XCTAssertEqual(readyNotifs, [largeID])

        // 3. Opening the app triggers `reclaimFromBackground`, which merges & saves the large task immediately.
        await queue.reclaimFromBackground(taskIDs: [])
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == largeID })?.status == .done
        }
        let finalMerges = await mergeCount.value
        XCTAssertEqual(finalMerges, 2)
        let completedTasks = await queue.tasks()
        let completedLarge = try XCTUnwrap(completedTasks.first(where: { $0.id == largeID }))
        XCTAssertEqual(completedLarge.status, .done)
        XCTAssertNil(completedLarge.note, "Temporary ready-to-merge note must be cleared once completed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: largeWorkDir.path))
        let completedNotifs = await spyNotifier.completedTaskIDs
        XCTAssertEqual(Set(completedNotifs), Set([smallID, largeID]))
    }

    func testMeteredQueueDoesNotRepromptAfterDeclineAndDoesNotResumeOnOffline() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Queue-Decline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let netGuard = LiveNetGuard(policy: .ask, initialState: .cellular, startMonitor: false)
        await netGuard.recordCellularDeclined()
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

        let stream = await queue.events()
        let triggeredCountBox = ActorBox<Int>(0)
        let observer = Task {
            for await event in stream {
                if case .meteredGuardTriggered = event {
                    await triggeredCountBox.mutate { $0 += 1 }
                }
            }
        }
        defer { observer.cancel() }

        let media = ParsedMedia(
            id: "net-decline-1",
            key: "BiliBili:BVDecline",
            title: "拒绝流量后再入队测试",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BVDecline",
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P")]
        )
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())

        try await waitUntil(timeout: 3.0) {
            let rec = await queue.tasks().first(where: { $0.id == task.id })
            return rec?.status == .paused && rec?.heldByNetwork == true
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        let triggeredCount = await triggeredCountBox.value
        XCTAssertEqual(triggeredCount, 0, "Enqueuing after user declined cellular must hold silently without re-prompting")

        // Transitioning to offline must NOT resume held tasks.
        await netGuard.simulatePathState(.offline)
        try await Task.sleep(nanoseconds: 100_000_000)
        let duringOffline = await queue.tasks().first(where: { $0.id == task.id })
        XCTAssertEqual(duringOffline?.status, .paused)
        XCTAssertEqual(duringOffline?.heldByNetwork, true)

        // Returning to expensive/constrained Wi-Fi automatically resumes and completes.
        await netGuard.simulatePathSnapshot(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFi: true,
            availableInterfaceTypes: [.wifi, .cellular],
            isExpensive: true,
            isConstrained: true
        ))
        try await waitUntil(timeout: 5.0) {
            await queue.tasks().first(where: { $0.id == task.id })?.status == .done
        }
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

actor RecordingPhotoBackend: PhotoLibraryBackend {
    private(set) var saved: [(source: String, originalFilename: String?)] = []

    func saveVideo(at fileURL: URL, originalFilename: String?) async throws -> String {
        saved.append((fileURL.lastPathComponent, originalFilename))
        return "rec-video-\(saved.count)"
    }

    func saveImage(at fileURL: URL, originalFilename: String?) async throws -> String {
        saved.append((fileURL.lastPathComponent, originalFilename))
        return "rec-image-\(saved.count)"
    }

    func assetExists(localIdentifier: String) async -> Bool { !localIdentifier.isEmpty }
}

struct StubPhotoBackend: PhotoLibraryBackend {
    func saveVideo(at fileURL: URL, originalFilename: String?) async throws -> String { "stub-video-\(UUID().uuidString)" }
    func saveImage(at fileURL: URL, originalFilename: String?) async throws -> String { "stub-image-\(UUID().uuidString)" }
    func assetExists(localIdentifier: String) async -> Bool { !localIdentifier.isEmpty }
}

private actor ControllableDownloadRuntime: PythonRuntime {
    private(set) var startedTaskIDs: [String] = []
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
        let args = try JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as! [String: Any]
        startedTaskIDs.append(try XCTUnwrap(args["task_id"] as? String))
        activeCount += 1
        peakConcurrentDownloads = max(peakConcurrentDownloads, activeCount)
        defer { activeCount -= 1 }

        try? await Task.sleep(nanoseconds: delayNanoseconds)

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

        if function == PythonBridgeFunction.description {
            let dPath = URL(fileURLWithPath: outDir).appendingPathComponent("description.txt").path
            try Data("标题：视频\n\n简介：\n简介".utf8).write(to: URL(fileURLWithPath: dPath))
            let payload: [String: Any] = ["ok": true, "data": ["path": dPath]]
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
    let extractAudio: Bool
    let gif: Int?
    init(extractAudio: Bool = false, gif: Int? = nil) {
        self.extractAudio = extractAudio
        self.gif = gif
    }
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
                "files": [tsPath], "extractAudio": extractAudio,
                "gif": gif.map { $0 as Any } ?? NSNull(),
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
    private(set) var disposed: [String: String] = [:]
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
        if function == "dispose_task",
           let args = try JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: String],
           let id = args["task_id"] {
            disposed[id] = args["work_dir"]
        }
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
    func recordDownload(mediaKey: String, optionIndex: Int, savedURI: String, sizeBytes: Int64, qualitySuffix: String, outputs: [SavedOutput]?) async throws {
        try? await Task.sleep(nanoseconds: delayNanoseconds)
        try await inner.recordDownload(mediaKey: mediaKey, optionIndex: optionIndex, savedURI: savedURI, sizeBytes: sizeBytes, qualitySuffix: qualitySuffix, outputs: outputs)
    }
    func historyDetails(id: Int64, mediaInfoJSON: String, locationLabel: String) async throws -> [HistoryDetailRow] {
        try await inner.historyDetails(id: id, mediaInfoJSON: mediaInfoJSON, locationLabel: locationLabel)
    }
    func historyOutputs(ids: [Int64]) async throws -> [Int64: [SavedOutput]] { try await inner.historyOutputs(ids: ids) }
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

private actor SelectionRuntime: PythonRuntime {
    let response: String
    private(set) var calls: [String] = []

    init(response: String) { self.response = response }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        calls.append(function)
        return response
    }
}

private actor UncertainPhotos: PhotoLibraryBackend, PhotoReceiptLookup {
    let hasPlaceholder: Bool
    let unavailable: Bool
    init(hasPlaceholder: Bool, unavailable: Bool) {
        self.hasPlaceholder = hasPlaceholder
        self.unavailable = unavailable
    }
    func lookupReceipt(_ id: String) async -> Bool? {
        if unavailable {
            checked.append(id)
            return nil
        }
        return await assetExists(localIdentifier: id)
    }
    private(set) var calls: [String] = []
    func saveImage(at fileURL: URL, originalFilename: String?) async throws -> String { try await saveVideo(at: fileURL, originalFilename: originalFilename) }
    func saveVideo(at fileURL: URL, originalFilename: String?) async throws -> String {
        let name = fileURL.lastPathComponent
        // Simulate the change block, then commit and lose completion.
        if hasPlaceholder { NativeMediaSaver.recordPlaceholder?(name) }
        calls.append(name)
        if name.hasPrefix("b.") && calls.filter({ $0 == name }).count == 1 { throw MediaSaverError.photoCommitUncertain }
        return name
    }
    private(set) var checked: [String] = []
    func assetExists(localIdentifier: String) async -> Bool {
        checked.append(localIdentifier)
        return calls.contains(localIdentifier)
    }
}

private actor PhotoChoiceRuntime: PythonRuntime {
    let gallery: Bool
    let note: String
    let photoMovie: Bool
    init(gallery: Bool, note: String = "", photoMovie: Bool = false) {
        self.gallery = gallery
        self.note = note
        self.photoMovie = photoMovie
    }
    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics { RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true) }
    func call(function: String, argsJSON: String) async throws -> String {
        guard function == PythonBridgeFunction.download else { return "{}" }
        let args = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any])
        let directory = URL(fileURLWithPath: try XCTUnwrap(args["out_dir"] as? String))
        let names = gallery ? ["a.jpg", "b.jpg"] : photoMovie ? ["a.jpg", "b.m4a"] : ["b.mp4"]
        let files = try names.map { name -> String in
            let url = directory.appendingPathComponent(name)
            try Data([1]).write(to: url)
            return url.path
        }
        let data: [String: Any] = ["files": files, "video_key": "Fixture:A", "title": "A", "gallery": gallery, "ext": "mp4", "note": note,
                                   "photoMovie": photoMovie]
        return String(decoding: try JSONSerialization.data(withJSONObject: ["ok": true, "data": data]), as: UTF8.self)
    }
}

private actor SkipExistingDualStreamRuntime: PythonRuntime {
    let videoSize: Int
    let audioSize: Int
    private(set) var totalDownloadCalls = 0
    private(set) var freshDownloadCount = 0
    private(set) var skippedExistingCount = 0

    private let fallback: Bool
    private var waitForHandoff: Bool

    func finishHandoff() { waitForHandoff = false }

    init(videoSize: Int = 64, audioSize: Int = 32, waitForHandoff: Bool = false, fallback: Bool = false) {
        self.fallback = fallback
        self.waitForHandoff = waitForHandoff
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
        while waitForHandoff { try await Task.sleep(nanoseconds: 10_000_000) }
        totalDownloadCalls += 1
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        let outDir = (args["out_dir"] as? String) ?? NSTemporaryDirectory()
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        let vURL = URL(fileURLWithPath: outDir).appendingPathComponent("video.mp4", isDirectory: false)
        let aURL = URL(fileURLWithPath: outDir).appendingPathComponent("audio.m4a", isDirectory: false)

        // The bridge clears prior inputs when switching from the requested option to B.
        if fallback, args["index"] as? Int == 0 {
            for url in [vURL, aURL] { try? FileManager.default.removeItem(at: url) }
        }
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
                "video_key": args["video_key"] ?? "",
                "title": args["title"] ?? "双流测试视频",
                "tag": "4K",
                "index": fallback ? 1 : 0,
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

private actor BackgroundWakeSpyNotifier: NotificationDelivering {
    private(set) var completedTaskIDs: [String] = []
    private(set) var readyToMergeTaskIDs: [String] = []

    func requestAuthorizationIfNeeded() async {}
    func notifyDownloadCompleted(taskID: String, title: String, tag: String, savedWhere: String) async {
        completedTaskIDs.append(taskID)
    }
    func notifyDownloadFailed(taskID: String, title: String, error: String) async {}
    func notifyBackgroundPaused(pausedCount: Int) async {}
    func notifyBackgroundReadyToMerge(taskID: String, title: String) async {
        readyToMergeTaskIDs.append(taskID)
    }
    func notifyMeteredPaused(pausedCount: Int, remainingBytes: Int64) async {}
    func cancelMeteredNotification() async {}
}

private actor ResumableGatedDownloadRuntime: PythonRuntime {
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
        cancelledIDs.remove(taskID)
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let partPath = URL(fileURLWithPath: outDir).appendingPathComponent("partial.part")
        try Data("partial".utf8).write(to: partPath)

        startedCount += 1
        for _ in 0..<250 {
            if cancelledIDs.contains(taskID) || Task.isCancelled {
                return "{\"ok\":true,\"data\":{\"error\":\"已取消\",\"cancelled\":true}}"
            }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return "{\"ok\":true,\"data\":{\"error\":\"timeout\"}}"
    }
}

private actor SpyQueueBackgroundTransfer: BackgroundTransfer {
    struct ReclaimCall: Equatable, Sendable {
        let taskID: String
        let flushCompleted: Bool
        let workDirExisted: Bool
    }

    private(set) var cancelAndReclaimCalls: [ReclaimCall] = []
    private(set) var reclaimAllCallCount = 0
    private var workDirChecksByTaskID: [String: URL] = [:]

    func setWorkDirToCheck(_ url: URL, forTaskID taskID: String) {
        workDirChecksByTaskID[taskID] = url
    }

    func beginContinuedProcessing(taskID: String, title: String) async {}
    func updateContinuedProgress(taskID: String, completedBytes: Int64, totalBytes: Int64) async {}
    func endContinuedProcessing(taskID: String, success: Bool) async {}
    func prepareHandoff(taskID: String) async throws -> [BackgroundChunkRange] { [] }
    func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) async {
        completionHandler()
    }
    func reconcilePendingChunks() async throws -> Int { 0 }
    func reconcilePendingChunks(forTaskID taskID: String) async throws -> Int { 0 }

    func cancelAndReclaim(taskID: String, flushCompleted: Bool) async -> Bool {
        let existed: Bool
        if let dir = workDirChecksByTaskID[taskID] {
            existed = FileManager.default.fileExists(atPath: dir.path)
        } else {
            existed = true
        }
        cancelAndReclaimCalls.append(ReclaimCall(taskID: taskID, flushCompleted: flushCompleted, workDirExisted: existed))
        return true
    }

    func reclaimAllToForeground() async -> [String] {
        reclaimAllCallCount += 1
        return []
    }
}

private actor RoundTripHandoffMockRuntime: PythonRuntime {
    let fullPayload: Data
    let stepBytes: Int
    let streamURL: URL
    let maxChunkBytes: Int64

    private(set) var downloadStartCount = 0
    private(set) var observedDoneOffsets: [Int64] = []
    private var cancelledIDs: Set<String> = []
    private var workDirsByTaskID: [String: URL] = [:]

    init(fullPayload: Data, stepBytes: Int, streamURL: URL, maxChunkBytes: Int64) {
        self.fullPayload = fullPayload
        self.stepBytes = stepBytes
        self.streamURL = streamURL
        self.maxChunkBytes = maxChunkBytes
    }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func cancelTask(taskID: String) async {
        cancelledIDs.insert(taskID)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        switch function {
        case PythonBridgeFunction.download:
            let taskID = (args["task_id"] as? String) ?? ""
            let outDir = (args["out_dir"] as? String) ?? NSTemporaryDirectory()
            let workDir = URL(fileURLWithPath: outDir, isDirectory: true)
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            workDirsByTaskID[taskID] = workDir
            cancelledIDs.remove(taskID)

            let finalURL = workDir.appendingPathComponent("video.mp4", isDirectory: false)
            let partURL = workDir.appendingPathComponent("video.mp4.part", isDirectory: false)
            let stateURL = workDir.appendingPathComponent("video.mp4.part.vdstate", isDirectory: false)

            // If background URLSession already completed and renamed the stream, finish immediately.
            if FileManager.default.fileExists(atPath: finalURL.path) {
                let payload: [String: Any] = [
                    "ok": true,
                    "data": [
                        "files": [finalURL.path],
                        "subs": [],
                        "title": "多轮前后台交接回归",
                        "tag": "1080P",
                        "index": 0,
                        "ext": "mp4"
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: payload)
                return String(data: data, encoding: .utf8)!
            }

            let existingSnapshot = try? VDStateFile.read(at: stateURL)
            let currentDone = existingSnapshot?.segments.first?.remainingStart ?? 0
            observedDoneOffsets.append(currentDone)
            downloadStartCount += 1

            let total = Int64(fullPayload.count)
            let nextDone = min(total, currentDone + Int64(stepBytes))
            var partData: Data
            if FileManager.default.fileExists(atPath: partURL.path),
               let loaded = try? Data(contentsOf: partURL),
               loaded.count == fullPayload.count {
                partData = loaded
            } else {
                partData = Data(count: fullPayload.count)
            }
            if nextDone > currentDone {
                partData.replaceSubrange(
                    Int(currentDone)..<Int(nextDone),
                    with: fullPayload.subdata(in: Int(currentDone)..<Int(nextDone))
                )
            }
            try partData.write(to: partURL)
            try VDStateFile.write(
                VDStateFile.Snapshot(
                    total: total,
                    segments: [VDStateFile.Segment(start: 0, end: total, done: nextDone)]
                ),
                to: stateURL
            )

            // Wait for background handoff cancellation.
            for _ in 0..<250 {
                if cancelledIDs.contains(taskID) || Task.isCancelled {
                    return "{\"ok\":true,\"data\":{\"error\":\"已取消\",\"cancelled\":true}}"
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return "{\"ok\":true,\"data\":{\"error\":\"timeout\"}}"

        case PythonBridgeFunction.handoffExport:
            let taskID = (args["task_id"] as? String) ?? ""
            guard let workDir = workDirsByTaskID[taskID] else {
                return "{\"ok\":true,\"data\":{\"supportsBackgroundHandoff\":false,\"streams\":[]}}"
            }
            let partURL = workDir.appendingPathComponent("video.mp4.part", isDirectory: false)
            let stateURL = workDir.appendingPathComponent("video.mp4.part.vdstate", isDirectory: false)
            let snapshot = try VDStateFile.read(at: stateURL)
            let ranges = snapshot.segments.compactMap { seg -> [String: Any]? in
                guard seg.remainingLength > 0 else { return nil }
                return [
                    "streamIndex": 0,
                    "startOffset": seg.remainingStart,
                    "endOffset": seg.end
                ]
            }
            let payload: [String: Any] = [
                "ok": true,
                "data": [
                    "taskID": taskID,
                    "supportsBackgroundHandoff": true,
                    "streams": [[
                        "streamIndex": 0,
                        "urlCandidates": [streamURL.absoluteString],
                        "headers": [:],
                        "partFilePath": partURL.path,
                        "stateFilePath": stateURL.path,
                        "totalBytes": snapshot.total,
                        "maxChunkBytes": maxChunkBytes,
                        "remainingRanges": ranges
                    ]]
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return String(data: data, encoding: .utf8)!

        case PythonBridgeFunction.handoffImport:
            let doneRanges = (args["done_ranges"] as? [[String: Any]]) ?? []
            var rangesByPartPath: [String: [HandoffDoneRange]] = [:]
            for item in doneRanges {
                guard let partPath = item["part_file_path"] as? String,
                      let start = (item["start_offset"] as? NSNumber)?.int64Value,
                      let end = (item["end_offset"] as? NSNumber)?.int64Value else {
                    continue
                }
                rangesByPartPath[partPath, default: []].append(
                    HandoffDoneRange(partFilePath: partPath, startOffset: start, endOffset: end)
                )
            }
            var completed: [String] = []
            for (partPath, ranges) in rangesByPartPath {
                let stateURL = URL(fileURLWithPath: partPath + ".vdstate", isDirectory: false)
                let snap = try VDStateFile.subtractCompletedRanges(ranges, in: stateURL)
                if snap.isComplete, partPath.hasSuffix(".part") {
                    let finalPath = String(partPath.dropLast(5))
                    let fm = FileManager.default
                    if fm.fileExists(atPath: finalPath) { try? fm.removeItem(atPath: finalPath) }
                    try fm.moveItem(atPath: partPath, toPath: finalPath)
                    completed.append(finalPath)
                    try? fm.removeItem(at: stateURL)
                }
            }
            return try BridgeJSONCodec.encodeObject(["ok": true, "data": [
                "updatedFiles": rangesByPartPath.count, "completedFiles": completed, "remainingBytes": 0
            ]])

        default:
            return "{\"ok\":true,\"data\":{}}"
        }
    }
}

private final class QueueRangeMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct Entry {
        let data: Data
        let holdFromRequestIndex: Int?
    }

    private static let lock = NSLock()
    private static var entries: [URL: Entry] = [:]
    private static var requestCountByURL: [URL: Int] = [:]

    private let instanceLock = NSLock()
    private var finished = false

    static func register(url: URL, data: Data, holdFromRequestIndex: Int? = nil) {
        lock.lock()
        entries[url] = Entry(data: data, holdFromRequestIndex: holdFromRequestIndex)
        requestCountByURL[url] = 0
        lock.unlock()
    }

    static func unregister(url: URL) {
        lock.lock()
        entries.removeValue(forKey: url)
        requestCountByURL.removeValue(forKey: url)
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        lock.lock()
        let exists = entries[url] != nil
        lock.unlock()
        return exists
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let (entry, reqIndex): (Entry?, Int) = Self.lock.withLock {
            let idx = Self.requestCountByURL[url] ?? 0
            Self.requestCountByURL[url] = idx + 1
            return (Self.entries[url], idx)
        }
        guard let entry else { return }

        if let holdIdx = entry.holdFromRequestIndex, reqIndex >= holdIdx {
            return
        }

        let total = entry.data.count
        var start = 0
        var endInclusive = total - 1
        var statusCode = 200
        if let rangeHeader = request.value(forHTTPHeaderField: "Range"),
           rangeHeader.hasPrefix("bytes=") {
            let parts = rangeHeader.dropFirst("bytes=".count).split(separator: "-")
            if parts.count == 2, let s = Int(parts[0]), let e = Int(parts[1]) {
                start = max(0, s)
                endInclusive = min(total - 1, e)
                statusCode = 206
            }
        }
        let slice = entry.data.subdata(in: start..<(endInclusive + 1))
        var headers: [String: String] = ["Content-Length": "\(slice.count)"]
        if statusCode == 206 {
            headers["Content-Range"] = "bytes \(start)-\(endInclusive)/\(total)"
        }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            return
        }

        instanceLock.lock()
        let alreadyFinished = finished
        finished = true
        instanceLock.unlock()
        guard !alreadyFinished else { return }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: slice)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        instanceLock.lock()
        finished = true
        instanceLock.unlock()
    }
}

actor QueueTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var calls = 0
    var waiting: Bool { continuation != nil }
    func holdFirst() async {
        calls += 1
        if calls == 1 { await withCheckedContinuation { continuation = $0 } }
    }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private struct GatedGuard: NetGuard {
    let gate: QueueTestGate?
    let policy = MeteredNetworkPolicy.allow
    var isBlocked: Bool { get async { await gate?.holdFirst(); return false } }
    func currentState() async -> NetworkPathState { .wifi }
    func setPolicy(_ policy: MeteredNetworkPolicy) async {}
    func stateStream() async -> AsyncStream<NetworkPathState> { AsyncStream { $0.finish() } }
}

extension LiveDownloadQueueTests {
    func testConcurrentEnqueuesAndCancellationsRespectEveryLimit() async throws {
        for limit in 1...3 {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = StoragePaths.temporary(root: root)
            let store = try GRDBDownloadStore(paths: paths)
            let runtime = ControllableDownloadRuntime(delayNanoseconds: 12_000_000)
            let queue = LiveDownloadQueue(
                store: store, progressStore: LiveProgressStore(), pythonRuntime: runtime,
                mediaSaver: FakeMediaSaver(), library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
                netGuard: GatedGuard(gate: nil), preferencesStore: FakePreferencesStore(), paths: paths,
                notifier: NoopNotifier(),
                maxConcurrentDownloads: limit)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for i in 0..<120 {
                    group.addTask {
                        let key = "\(i)"
                        let item = try await queue.enqueue(
                            media: ParsedMedia(
                                id: key, key: key, title: key, platform: "test",
                                sourceURL: "https://example.invalid/" + key,
                                options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P")]),
                            optionIndex: 0, flags: DownloadFlags())
                        if i % 2 == 0 { await queue.cancel(taskID: item.id) }
                    }
                }
                try await group.waitForAll()
            }
            try await waitUntil(timeout: 20) {
                await queue.tasks().allSatisfy { $0.status == .done || $0.status == .cancelled }
            }
            let peak = await runtime.peakConcurrentDownloads
            let starts = await runtime.startedTaskIDs
            let tasks = await queue.tasks()

            XCTAssertEqual(starts.count, Set(starts).count)
            XCTAssertLessThanOrEqual(peak, limit)
            XCTAssertEqual(tasks.count, 120)
        }
    }

    func testCancelDuringRunningWritePersistsCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let store = CountingDownloadStore(wrapping: try GRDBDownloadStore(paths: paths))
        let gate = QueueTestGate()
        await store.gateRunning(gate)
        let runtime = ControllableDownloadRuntime(delayNanoseconds: 10_000_000)
        let queue = LiveDownloadQueue(
            store: store, progressStore: LiveProgressStore(), pythonRuntime: runtime,
            mediaSaver: FakeMediaSaver(), library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: GatedGuard(gate: nil), preferencesStore: FakePreferencesStore(), paths: paths,
            notifier: NoopNotifier(), maxConcurrentDownloads: 1)
        let first = Task {
            try await queue.enqueue(
                media: ParsedMedia(
                    id: "A", key: "A", title: "A", platform: "test",
                    sourceURL: "https://example.invalid/A",
                    options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P")]),
                optionIndex: 0, flags: DownloadFlags())
        }
        try await waitUntil(timeout: 2) { await gate.waiting }
        let id = await queue.tasks()[0].id
        await queue.cancel(taskID: id)
        await gate.release()
        let item = try await first.value
        let persisted = try await store.fetchTask(id: id)
        let peak = await runtime.peakConcurrentDownloads
        XCTAssertEqual(item.status, .cancelled)
        XCTAssertEqual(peak, 0)
        XCTAssertEqual(persisted?.status, .cancelled)
    }

    func testPartialImportWithoutPlanNeverNotifies() async throws { try await checkIncompleteWake(missingPlan: true) }
    func testSkippedImportWithPlanNeverNotifies() async throws { try await checkIncompleteWake(missingPlan: false) }
    func testCompletedImportWithoutPlanNeverNotifies() async throws {
        try await checkIncompleteWake(missingPlan: true, complete: true)
    }

    private func checkIncompleteWake(missingPlan: Bool, complete: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let store = try GRDBDownloadStore(paths: paths)
        let progress = LiveProgressStore()
        let notifier = BackgroundWakeSpyNotifier()
        let net = GatedGuard(gate: nil)
        let id = "review"
        let work = paths.workDirectory(forTaskID: id)
        let part = work.appendingPathComponent("video.mp4.part")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try await store.upsertTask(
            DownloadTaskRecord(
                id: id, title: id, platform: "test", optionLabel: "test",
                status: .backgroundDownloading, workDirectory: work.path, totalBytes: 8))
        let response: String
        if complete {
            try Data(count: 8).write(to: part)
            response = try BridgeJSONCodec.encodeObject([
                "ok": true,
                "data": [
                    "taskID": id, "updatedFiles": 1, "completedFiles": [part.deletingPathExtension().path],
                    "remainingBytes": 0,
                ],
            ])
        } else if missingPlan {
            try Data(count: 4).write(to: part)
            response =
                #"{"ok":true,"data":{"taskID":"review","updatedFiles":1,"completedFiles":[],"remainingBytes":4}}"#
        } else {
            try Data(count: 8).write(to: part)
            let stream = BackgroundHandoffStreamMeta(
                streamIndex: 0, urlCandidates: ["https://example.invalid/"], partFilePath: part.path,
                stateFilePath: part.path + ".vdstate", totalBytes: 8)
            try BackgroundHandoffPlanStore.save(
                BackgroundHandoffPlan(taskID: id, totalBytes: 8, streams: [stream]), paths: paths)
            response =
                #"{"ok":true,"data":{"taskID":"review","updatedFiles":0,"completedFiles":[],"remainingBytes":0}}"#
        }
        _ = try await store.replaceChunks(
            taskID: id,
            with: [
                BackgroundChunkRecord(
                    id: 0, taskID: id, streamIndex: 0,
                    partFilePath: part.path, startOffset: 0, endOffset: missingPlan && !complete ? 4 : 8,
                    state: .completed)
            ])
        let runtime = SelectionRuntime(response: response)
        let transfer = LiveBackgroundTransfer(
            store: store, pythonRuntime: runtime, progressStore: progress, netGuard: net, paths: paths,
            sessionConfiguration: .ephemeral)
        let queue = LiveDownloadQueue(
            store: store, progressStore: progress, pythonRuntime: runtime,
            mediaSaver: FakeMediaSaver(), library: FakeLibrary(), backgroundTransfer: transfer,
            netGuard: net, preferencesStore: FakePreferencesStore(), paths: paths, notifier: notifier,
            maxInlineBackgroundFinishBytes: 1)
        let fired = expectation(description: "callback")
        let identifier = LiveBackgroundTransfer.defaultSessionIdentifier
        await transfer.handleBackgroundSessionEvents(identifier: identifier) { fired.fulfill() }
        transfer.handleBackgroundSessionFinished(identifier: identifier)
        await fulfillment(of: [fired], timeout: 2)
        let ids = await notifier.readyToMergeTaskIDs
        let item = await queue.tasks().first
        XCTAssertLessThan(progress.snapshotSync()[LiveProgressStore.videoKey(for: id)]?.fractionCompleted ?? 0, 1)
        let persisted = try await store.fetchTask(id: id)
        XCTAssertEqual(persisted?.downloadedBytes, 0)
        XCTAssertTrue(ids.isEmpty)
        XCTAssertNotEqual(item?.downloadedBytes, 8)
    }

    func testSessionFinishBeforeRegistrationCompletesLateHandler() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let store = CountingDownloadStore(wrapping: try GRDBDownloadStore(paths: paths))
        let gate = QueueTestGate()
        await store.gateRead(gate)
        let transfer = LiveBackgroundTransfer(
            store: store, pythonRuntime: FakePythonRuntime(), progressStore: LiveProgressStore(),
            netGuard: GatedGuard(gate: nil), paths: paths, sessionConfiguration: .ephemeral)
        let identifier = LiveBackgroundTransfer.defaultSessionIdentifier
        let fired = expectation(description: "late registered callback")
        // Keep the normal 25 s deadline: a short one can expire before the handler registers and drop this
        // finish, and could also fire the handler by itself. Here only the finish can fire it in time.
        transfer.handleBackgroundSessionFinished(identifier: identifier)
        try await waitUntil(timeout: 5) { await gate.waiting }
        await transfer.handleBackgroundSessionEvents(identifier: identifier) { fired.fulfill() }
        await gate.release()
        await fulfillment(of: [fired], timeout: 2)
    }
}

extension LiveDownloadQueueTests {
    func testRecoveryReadsOneSnapshotAndKeepsPendingChunks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let store = CountingDownloadStore(wrapping: try GRDBDownloadStore(paths: paths))
        try await store.upsertTask(
            DownloadTaskRecord(
                id: "A", title: "A", platform: "test", optionLabel: "test", status: .backgroundDownloading,
                workDirectory: root.path))
        _ = try await store.replaceChunks(
            taskID: "A",
            with: [
                BackgroundChunkRecord(
                    taskID: "A", streamIndex: 0, partFilePath: root.appendingPathComponent("video.part").path,
                    startOffset: 0, endOffset: 4, state: .pending)
            ])
        let transfer = LiveBackgroundTransfer(
            store: store, pythonRuntime: FakePythonRuntime(), progressStore: LiveProgressStore(),
            netGuard: GatedGuard(gate: nil), paths: paths, sessionConfiguration: .ephemeral)
        let queue = LiveDownloadQueue(
            store: store, progressStore: LiveProgressStore(), pythonRuntime: FakePythonRuntime(),
            mediaSaver: FakeMediaSaver(), library: FakeLibrary(), backgroundTransfer: transfer,
            netGuard: GatedGuard(gate: nil), preferencesStore: FakePreferencesStore(), paths: paths,
            notifier: NoopNotifier())
        await queue.recoverAfterLaunch()
        let snapshots = await store.snapshots
        let all = await store.allReads
        let chunks = try await store.fetchChunks(taskID: "A", states: nil)
        XCTAssertEqual(snapshots, 1)
        XCTAssertEqual(all, 0)
        XCTAssertEqual(chunks.map(\.state), [.pending])
    }

    func testRegistrationDeadlineDoesNotRequireFinishEvent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let store = try GRDBDownloadStore(paths: paths)
        let transfer = LiveBackgroundTransfer(
            store: store, pythonRuntime: FakePythonRuntime(), progressStore: LiveProgressStore(),
            netGuard: GatedGuard(gate: nil), paths: paths, sessionConfiguration: .ephemeral)
        let fired = expectation(description: "registration deadline")
        fired.assertForOverFulfill = true
        let id = LiveBackgroundTransfer.defaultSessionIdentifier
        transfer.registerBackgroundSessionEvents(identifier: id, deadline: .now + .milliseconds(40)) { fired.fulfill() }
        await fulfillment(of: [fired], timeout: 2)
        transfer.handleBackgroundSessionFinished(identifier: id)
    }

    func testLateFinishAfterDeadlineCannotCompleteNextWake() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let store = try GRDBDownloadStore(paths: paths)
        let transfer = LiveBackgroundTransfer(
            store: store, pythonRuntime: FakePythonRuntime(), progressStore: LiveProgressStore(),
            netGuard: GatedGuard(gate: nil), paths: paths, sessionConfiguration: .ephemeral)
        let first = expectation(description: "first wake deadline")
        let second = ActorBox(false)
        let id = LiveBackgroundTransfer.defaultSessionIdentifier

        transfer.registerBackgroundSessionEvents(identifier: id, deadline: .now + .milliseconds(40)) { first.fulfill() }
        await fulfillment(of: [first], timeout: 2)
        transfer.handleBackgroundSessionFinished(identifier: id)

        transfer.registerBackgroundSessionEvents(identifier: id, deadline: .now + .seconds(2)) {
            Task { await second.mutate { $0 = true } }
        }
        try await Task.sleep(for: .milliseconds(180))
        let firedEarly = await second.value
        XCTAssertFalse(firedEarly)

        transfer.handleBackgroundSessionFinished(identifier: id, timeout: .milliseconds(40))
        try await waitUntil(timeout: 2) { await second.value }
    }

    func testOverlappingSessionRegistrationsBothComplete() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let store = try GRDBDownloadStore(paths: paths)
        let transfer = LiveBackgroundTransfer(
            store: store, pythonRuntime: FakePythonRuntime(), progressStore: LiveProgressStore(),
            netGuard: GatedGuard(gate: nil), paths: paths, sessionConfiguration: .ephemeral)
        let identifier = LiveBackgroundTransfer.defaultSessionIdentifier
        let first = expectation(description: "first callback")
        let second = expectation(description: "second callback")
        await transfer.handleBackgroundSessionEvents(identifier: identifier) { first.fulfill() }
        await transfer.handleBackgroundSessionEvents(identifier: identifier) { second.fulfill() }
        transfer.handleBackgroundSessionFinished(identifier: identifier, timeout: .milliseconds(100))
        transfer.handleBackgroundSessionFinished(identifier: identifier, timeout: .milliseconds(100))
        await fulfillment(of: [first, second], timeout: 2)
    }
}

// MARK: - A stop request must survive every change between foreground and background

/// A worker that stops only when told to, and a handoff export that can be held open.
private actor StopOrderRuntime: PythonRuntime {
    private let url: URL
    private var workers: [String: CheckedContinuation<Void, Never>] = [:]
    private var export: CheckedContinuation<Void, Never>?
    private var workDirs: [String: URL] = [:]
    private var holdsExport = false
    private var refusesExport = false
    private var stopSignal: CheckedContinuation<Void, Never>?
    private var holdsStopSignal = false
    private(set) var starts = 0
    private(set) var stopRequests: Set<String> = []
    private(set) var stopSignals = 0

    init(url: URL) { self.url = url }

    var exporting: Bool { export != nil }
    func isWorking(_ id: String) -> Bool { workers[id] != nil }
    func holdExport() { holdsExport = true }
    func refuseExport() { refusesExport = true }
    func finishStopping(_ id: String) { workers.removeValue(forKey: id)?.resume() }
    func finishExport() { export?.resume(); export = nil }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }
    func holdStopSignal() { holdsStopSignal = true }
    func releaseStopSignal() { holdsStopSignal = false; stopSignal?.resume(); stopSignal = nil }
    func cancelTask(taskID: String) async {
        stopRequests.insert(taskID)
        stopSignals += 1
        if holdsStopSignal {
            await withCheckedContinuation { stopSignal = $0 }
            finishStopping(taskID)
        }
    }

    func call(function: String, argsJSON: String) async throws -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        let id = (args["task_id"] as? String) ?? ""
        switch function {
        case PythonBridgeFunction.download:
            starts += 1
            let dir = URL(fileURLWithPath: args["out_dir"] as? String ?? "")
            workDirs[id] = dir
            let part = dir.appendingPathComponent("v.mp4.part")
            try Data(count: 4_000).write(to: part)
            try VDStateFile.write(.init(total: 4_000, segments: [.init(start: 0, end: 4_000, done: 0)]),
                                  to: part.appendingPathExtension("vdstate"))
            await withCheckedContinuation { workers[id] = $0 }
            return "{\"ok\":true,\"data\":{\"error\":\"已取消\",\"cancelled\":true}}"
        case PythonBridgeFunction.handoffExport:
            if holdsExport { await withCheckedContinuation { export = $0 } }
            if refusesExport { return "{\"ok\":true,\"data\":{\"taskID\":\"\(id)\",\"supportsBackgroundHandoff\":false,\"streams\":[]}}" }
            guard let part = workDirs[id]?.appendingPathComponent("v.mp4.part") else { return "{\"ok\":true,\"data\":{}}" }
            let payload = HandoffExportPayload(taskID: id, supportsBackgroundHandoff: true, streams: [HandoffStreamPlan(
                streamIndex: 0, urlCandidates: [url.absoluteString], headers: [:], partFilePath: part.path,
                stateFilePath: part.path + ".vdstate", totalBytes: 4_000, maxChunkBytes: 4_000,
                remainingRanges: [BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: 4_000)]
            )])
            return "{\"ok\":true,\"data\":\(String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))}"
        default:
            return "{\"ok\":true,\"data\":{}}"
        }
    }
}

extension LiveDownloadQueueTests {
    private struct StopOrder {
        let queue: LiveDownloadQueue
        let transfer: LiveBackgroundTransfer
        let runtime: StopOrderRuntime
        let store: GRDBDownloadStore
        let paths: StoragePaths

        func add() async throws -> String {
            let id = try await queue.enqueue(
                media: ParsedMedia(id: "A", key: "parse:1", title: "A", platform: "test", sourceURL: "https://example.invalid/A",
                                   options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P")]),
                optionIndex: 0, flags: DownloadFlags()
            ).id
            for _ in 0..<500 {
                if await runtime.isWorking(id) { return id }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CocoaError(.featureUnsupported)
        }

        func status(_ id: String) async -> DownloadStatus? { await queue.tasks().first { $0.id == id }?.status }

        func toBackground(_ ids: [String], isExpired: @escaping @Sendable () -> Bool = { false }) async {
            await transfer.handleAppDidEnterBackground(activeTaskIDs: ids, isExpired: isExpired) {
                await queue.pause(taskID: $0, reason: .backgroundSuspended)
            }
        }

        func toForeground() async {
            await queue.reclaimFromBackground(taskIDs: await transfer.reclaimAllToForeground())
        }
    }

    private func makeStopOrder(progress: any ProgressStore = LiveProgressStore()) throws -> StopOrder {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let store = try GRDBDownloadStore(paths: paths)
        let url = try XCTUnwrap(URL(string: "https://cdn.example.test/\(UUID().uuidString).mp4"))
        QueueRangeMockURLProtocol.register(url: url, data: Data(count: 4_000), holdFromRequestIndex: 0)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QueueRangeMockURLProtocol.self]
        let runtime = StopOrderRuntime(url: url)
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let transfer = LiveBackgroundTransfer(
            store: store, pythonRuntime: runtime, progressStore: progress, netGuard: netGuard,
            notifier: NoopNotifier(), paths: paths, sessionConfiguration: configuration)
        let queue = LiveDownloadQueue(
            store: store, progressStore: progress, pythonRuntime: runtime, mediaSaver: FakeMediaSaver(),
            library: FakeLibrary(), backgroundTransfer: transfer, netGuard: netGuard,
            preferencesStore: FakePreferencesStore(), paths: paths, notifier: NoopNotifier(), maxConcurrentDownloads: 2)
        return StopOrder(queue: queue, transfer: transfer, runtime: runtime, store: store, paths: paths)
    }

    /// Python needs time to stop. A cancel or pause made meanwhile must win over the background handoff.
    func testStopRequestSurvivesBackgroundHandoffWhileWorkerStops() async throws {
        enum Step { case cancel, pause, meteredPause, handoff }
        let cases: [(steps: [Step], expected: DownloadStatus)] = [
            ([.cancel, .handoff], .cancelled),
            ([.pause, .handoff], .paused),
            ([.cancel, .meteredPause], .cancelled),
            ([.handoff, .pause], .paused),
            ([.handoff, .cancel], .cancelled)
        ]
        for (steps, expected) in cases {
            let app = try makeStopOrder()
            let queue = app.queue
            let id = try await app.add()

            var handoff: Task<Bool, Never>?
            for step in steps {
                switch step {
                case .cancel: await queue.cancel(taskID: id)
                case .pause: await queue.pause(taskID: id, reason: .user)
                case .meteredPause: await queue.pauseAll(reason: .meteredNetwork)
                case .handoff:
                    handoff = Task { await queue.suspendForBackgroundHandoff(taskID: id) }
                    try await Task.sleep(for: .milliseconds(100)) // the handoff now waits for the worker
                }
            }
            await app.runtime.finishStopping(id)
            if let handoff {
                let handedOff = await handoff.value
                XCTAssertFalse(handedOff, "\(steps)")
            }
            try await waitUntil(timeout: 5) { await queue.tasks().first?.status != .running }
            let status = await queue.tasks().first?.status
            XCTAssertEqual(status, expected, "\(steps)")
            // A task that is already paused or cancelled is not handed off either.
            let again = await queue.suspendForBackgroundHandoff(taskID: id)
            XCTAssertFalse(again, "\(steps)")
        }
    }

    func testNetworkNeverRestartsWhatTheUserStopped() async throws {
        for (first, second) in [(PauseReason.user, PauseReason.meteredNetwork), (.meteredNetwork, .user)] {
            let app = try makeStopOrder()
            let id = try await app.add()
            await app.queue.pause(taskID: id, reason: first)
            await app.queue.pause(taskID: id, reason: second)
            await app.runtime.finishStopping(id)
            try await waitUntil(timeout: 5) { await app.status(id) == .paused }
            await app.queue.waitForStops { false }
            await app.queue.resumeHeldByNetwork()
            try await Task.sleep(for: .milliseconds(100))
            var starts = await app.runtime.starts
            XCTAssertEqual(starts, 1, "\(first) then \(second)")
            let saved = try await app.store.fetchTask(id: id)
            XCTAssertEqual(saved?.heldByNetwork, false)

            await app.queue.resume(taskID: id)
            try await waitUntil(timeout: 5) { await app.runtime.isWorking(id) }
            starts = await app.runtime.starts
            XCTAssertEqual(starts, 2, "the user can still resume it")
            await app.runtime.finishStopping(id)
        }
    }

    func testStopDuringExportStartsNoSystemDownload() async throws {
        for cancels in [true, false] {
            let app = try makeStopOrder()
            let id = try await app.add()
            await app.runtime.holdExport()
            let handoff = Task { try await app.transfer.prepareHandoff(taskID: id) }
            try await Task.sleep(for: .milliseconds(100)) // the handoff waits for the worker
            await app.runtime.finishStopping(id)
            try await waitUntil(timeout: 5) { await app.runtime.exporting }
            if cancels { await app.queue.cancel(taskID: id) } else { await app.queue.pause(taskID: id, reason: .user) }
            await app.runtime.finishExport()
            let ranges = try await handoff.value
            XCTAssertTrue(ranges.isEmpty)
            let chunks = try await app.store.fetchChunks(taskID: id, states: nil)
            XCTAssertTrue(chunks.isEmpty)
            await app.toForeground()
            try await Task.sleep(for: .milliseconds(100))
            let status = await app.status(id)
            XCTAssertEqual(status, cancels ? .cancelled : .paused)
            let starts = await app.runtime.starts
            XCTAssertEqual(starts, 1)
            let folderExists = FileManager.default.fileExists(atPath: app.paths.workDirectory(forTaskID: id).path)
            XCTAssertEqual(folderExists, !cancels)
        }
    }

    func testPauseWhileReturningToForegroundIsKept() async throws {
        for delay in 0..<10 {
            let app = try makeStopOrder()
            let id = try await app.add()
            let handoff = Task { await app.toBackground([id]) }
            try await Task.sleep(for: .milliseconds(30))
            await app.runtime.finishStopping(id)
            await handoff.value
            let returning = Task { await app.toForeground() }
            try await Task.sleep(for: .milliseconds(delay))
            await app.queue.pause(taskID: id, reason: .user)
            await returning.value
            try await Task.sleep(for: .milliseconds(50))
            await app.runtime.finishStopping(id) // if the download had already restarted, this pause stops it
            await app.queue.waitForStops { false }
            try await Task.sleep(for: .milliseconds(50))
            let status = await app.status(id)
            XCTAssertEqual(status, .paused, "after \(delay) ms")
            let working = await app.runtime.isWorking(id)
            XCTAssertFalse(working, "after \(delay) ms")
        }
    }

    func testAResumedDownloadIsHandedOverAgain() async throws {
        let app = try makeStopOrder()
        let id = try await app.add()
        await app.queue.pause(taskID: id, reason: .user)
        await app.runtime.finishStopping(id)
        try await waitUntil(timeout: 5) { await app.status(id) == .paused }
        await app.queue.waitForStops { false }
        var saved = try await app.store.fetchTask(id: id)
        XCTAssertEqual(saved?.flags.pausedByUser, true)
        await app.queue.resume(taskID: id)
        try await waitUntil(timeout: 5) { await app.runtime.isWorking(id) }
        saved = try await app.store.fetchTask(id: id)
        XCTAssertNil(saved?.flags.pausedByUser)
        let handoff = Task { await app.toBackground([id]) }
        try await Task.sleep(for: .milliseconds(100)) // the handoff waits for the worker
        await app.runtime.finishStopping(id)
        await handoff.value
        let status = await app.status(id)
        XCTAssertEqual(status, .backgroundDownloading)
        let chunks = try await app.store.fetchChunks(taskID: id, states: nil)
        XCTAssertEqual(chunks.count, 1)
    }

    func testQuickReturnRestartsTheDownload() async throws {
        let app = try makeStopOrder()
        let id = try await app.add()
        let returned = ReturnFlag()
        let handoff = Task { await app.toBackground([id], isExpired: { returned.isSet }) }
        try await Task.sleep(for: .milliseconds(100)) // the handoff waits for the worker
        returned.set()
        await app.toForeground()
        await app.runtime.finishStopping(id)
        await handoff.value
        try await waitUntil(timeout: 5) { await app.runtime.isWorking(id) }
        let status = await app.status(id)
        XCTAssertEqual(status, .running)
        await app.runtime.finishStopping(id)
    }

    func testSlowStopDoesNotDelayTheNextHandoff() async throws {
        let app = try makeStopOrder()
        let slow = try await app.add()
        let next = try await app.add()
        await app.queue.cancel(taskID: slow)
        let handoff = Task { await app.toBackground([slow, next]) }
        try await waitUntil(timeout: 5) { await app.runtime.stopRequests.contains(next) }
        await app.runtime.finishStopping(next)
        await handoff.value
        let nextStatus = await app.status(next)
        XCTAssertEqual(nextStatus, .backgroundDownloading)
        let stillStopping = await app.runtime.isWorking(slow)
        XCTAssertTrue(stillStopping)

        let limit = ContinuousClock.now + .milliseconds(200)
        await app.queue.waitForStops { ContinuousClock.now >= limit } // gives up when the time is over
        await app.runtime.finishStopping(slow)
        await app.queue.waitForStops { false }
        let slowStatus = await app.status(slow)
        XCTAssertEqual(slowStatus, .cancelled)
        await app.toForeground()
        try await waitUntil(timeout: 5) { await app.runtime.isWorking(next) }
        await app.runtime.finishStopping(next)
    }

    private func saveUnfinishedHandoff(_ status: DownloadStatus, in app: StopOrder) async throws -> String {
        let id = "from-last-launch"
        let work = app.paths.workDirectory(forTaskID: id)
        try await app.store.upsertTask(DownloadTaskRecord(
            id: id, title: "B", platform: "test", optionLabel: "1080P", status: status, workDirectory: work.path))
        try await app.store.insertChunks([BackgroundChunkRecord(
            id: 0, taskID: id, streamIndex: 0, partFilePath: work.appendingPathComponent("v.mp4.part").path,
            startOffset: 0, endOffset: 4_000, state: .pending)])
        return id
    }

    /// After a restart only the system can go on with this download, so leaving the app must not cancel it.
    func testLeavingTheAppKeepsASystemDownloadWithoutSelection() async throws {
        let app = try makeStopOrder()
        let id = try await saveUnfinishedHandoff(.backgroundDownloading, in: app)
        await app.queue.recoverAfterLaunch()
        let busy = [try await app.add(), try await app.add()]
        await app.queue.resume(taskID: id)
        var status = await app.status(id)
        XCTAssertEqual(status, .queued)
        await app.toBackground([id])
        status = await app.status(id)
        XCTAssertEqual(status, .backgroundDownloading)
        let chunks = try await app.store.fetchChunks(taskID: id, states: nil)
        XCTAssertEqual(chunks.count, 1)
        for id in busy { await app.runtime.finishStopping(id) }
    }

    func testOpeningTheAppStartsATaskThatAWakeLeftQueued() async throws {
        for isLaunch in [true, false] {
            let app = try makeStopOrder()
            let id = try await saveUnfinishedHandoff(.queued, in: app)
            await app.queue.resumeAfterBackgroundReconciliation(taskIDs: [id], waitForCompletion: true)
            if isLaunch { await app.queue.recoverAfterLaunch() } else { await app.queue.reclaimFromBackground(taskIDs: []) }
            try await waitUntil(timeout: 5) { await app.status(id) == .failed } // it asks for a new parse
        }
    }

    /// Neither download was stopped by the user; the first one takes long to stop.
    func testSlowWorkerDoesNotDelayTheNextHandoff() async throws {
        let app = try makeStopOrder()
        let slow = try await app.add()
        let next = try await app.add()
        let handoff = Task { await app.toBackground([slow, next]) }
        try await waitUntil(timeout: 5) { await app.runtime.stopRequests.contains(next) }
        await app.runtime.finishStopping(next)
        try await waitUntil(timeout: 5) { (try? await app.store.fetchChunks(taskID: next, states: nil).count) == 1 }
        let isSlow = await app.runtime.isWorking(slow)
        XCTAssertTrue(isSlow)
        await app.runtime.finishStopping(slow)
        await handoff.value
        for id in [slow, next] {
            let status = await app.status(id)
            XCTAssertEqual(status, .backgroundDownloading)
        }
    }

    /// Away, back and away again: only the last trip counts, whether the worker stops before or after it.
    func testLeavingTwiceHandsTheDownloadOver() async throws {
        for delay in [0, 1, 2, 4, 8, 80] {
            let app = try makeStopOrder()
            let id = try await app.add()
            let returned = ReturnFlag()
            let first = Task { await app.toBackground([id], isExpired: { returned.isSet }) }
            try await Task.sleep(for: .milliseconds(30))
            returned.set()
            if delay < 80 { await app.runtime.finishStopping(id) }
            await app.toForeground()
            try await Task.sleep(for: .milliseconds(delay))
            let second = Task { await app.toBackground([id]) }
            for _ in 0..<20 { // stops every worker, also one that was started in between
                try await Task.sleep(for: .milliseconds(10))
                if await app.runtime.stopRequests.contains(id) { await app.runtime.finishStopping(id) }
            }
            await first.value
            await second.value
            let end = await app.status(id)
            XCTAssertEqual(end, .backgroundDownloading, "after \(delay) ms")
            let chunks = try await app.store.fetchChunks(taskID: id, states: nil)
            XCTAssertEqual(chunks.count, 1, "after \(delay) ms")
        }
    }

    /// Some downloads (such as HLS) have no system download. The last trip has to pause them.
    func testLeavingTwicePausesWhatTheSystemCannotDownload() async throws {
        let app = try makeStopOrder()
        let id = try await app.add()
        await app.runtime.refuseExport()
        let returned = ReturnFlag()
        let first = Task { await app.toBackground([id], isExpired: { returned.isSet }) }
        try await waitUntil(timeout: 5) { await app.runtime.stopRequests.contains(id) }
        returned.set()
        await app.toForeground()
        let second = Task { await app.toBackground([id]) }
        try await Task.sleep(for: .milliseconds(30))
        await app.runtime.finishStopping(id)
        await first.value
        await second.value
        let status = await app.status(id)
        XCTAssertEqual(status, .paused)
    }

    /// The app does not list a task that the last trip is just giving back, because it still looks handed over.
    func testLeavingWhileTheLastHandoffIsUndoneHandsOver() async throws {
        let progress = HeldProgressStore()
        let app = try makeStopOrder(progress: progress)
        let id = try await app.add()
        let returned = ReturnFlag()
        let first = Task { await app.toBackground([id], isExpired: { returned.isSet }) }
        try await waitUntil(timeout: 5) { await app.runtime.stopRequests.contains(id) }
        returned.set()
        await app.runtime.finishStopping(id)
        try await waitUntil(timeout: 5) { await progress.isHeld } // the queue is taking the task back
        let second = Task { await app.toBackground([]) }
        try await Task.sleep(for: .milliseconds(30))
        await progress.release()
        for _ in 0..<20 { // a new worker may or may not have started before the second trip took over
            try await Task.sleep(for: .milliseconds(10))
            await app.runtime.finishStopping(id)
        }
        await first.value
        await second.value
        let status = await app.status(id)
        XCTAssertEqual(status, .backgroundDownloading)
    }

    /// The system ends continued processing while the app hands the same task over, or after the user came back.
    func testExpiredContinuedTaskLeavesANewerStateAlone() async throws {
        for comesBack in [false, true] {
            let app = try makeStopOrder()
            let id = try await app.add()
            await app.runtime.holdExport()
            let leaving = Task { if !comesBack { await app.toBackground([id]) } }
            try await Task.sleep(for: .milliseconds(30))
            let expiration = Task { await app.transfer.handleContinuedTaskExpiration(taskID: id) }
            try await Task.sleep(for: .milliseconds(30))
            await app.runtime.finishStopping(id)
            try await waitUntil(timeout: 5) { await app.runtime.exporting }
            if comesBack {
                await app.toForeground()
                try await waitUntil(timeout: 5) { await app.runtime.isWorking(id) }
            }
            await app.runtime.finishExport()
            try await Task.sleep(for: .milliseconds(100))
            await app.runtime.finishStopping(id) // a wrong pause would now be recorded
            await leaving.value
            await expiration.value
            let status = await app.status(id)
            XCTAssertNotEqual(status, .paused, "comes back: \(comesBack)")
        }
    }

    /// A stop signal that arrives late belongs to the old worker, not to the one started since.
    func testLateStopSignalSparesTheNextWorker() async throws {
        for handsOff in [false, true] {
            let app = try makeStopOrder()
            let id = try await app.add()
            await app.runtime.holdStopSignal()
            let stop = Task {
                if handsOff { _ = await app.queue.suspendForBackgroundHandoff(taskID: id) } else { await app.queue.pause(taskID: id) }
            }
            try await waitUntil(timeout: 5) { await app.runtime.stopRequests.contains(id) }
            await app.runtime.finishStopping(id)
            try await waitUntil(timeout: 5) { await app.status(id) != .running }
            if handsOff { await app.toForeground() } else { await app.queue.resume(taskID: id) }
            try await Task.sleep(for: .milliseconds(50))
            await app.runtime.releaseStopSignal() // stops whatever runs under this ID now
            await stop.value
            try await waitUntil(timeout: 5) { await app.runtime.isWorking(id) }
            let status = await app.status(id)
            XCTAssertEqual(status, .running, "hands off: \(handsOff)")
            await app.runtime.finishStopping(id)
        }
    }

    /// A handoff must not signal Python again: by then the user may be back and the next worker running.
    func testHandoffSendsOneStopSignal() async throws {
        let app = try makeStopOrder()
        let id = try await app.add()
        let handoff = Task { await app.toBackground([id]) }
        try await waitUntil(timeout: 5) { await app.runtime.stopRequests.contains(id) }
        await app.runtime.finishStopping(id)
        await handoff.value
        let signals = await app.runtime.stopSignals
        XCTAssertEqual(signals, 1)
    }

    /// Continued processing expires when the user is back and the download runs again.
    func testExpiredContinuedTaskSparesARestartedDownload() async throws {
        let app = try makeStopOrder()
        let id = try await app.add()
        await app.runtime.holdStopSignal()
        let expiration = Task { await app.transfer.handleContinuedTaskExpiration(taskID: id) }
        try await waitUntil(timeout: 5) { await app.runtime.stopRequests.contains(id) }
        await app.runtime.finishStopping(id)
        try await waitUntil(timeout: 5) { await app.status(id) == .backgroundDownloading }
        await app.toForeground()
        await app.runtime.releaseStopSignal()
        await expiration.value
        let status = await app.status(id)
        XCTAssertNotEqual(status, .paused)
        try await waitUntil(timeout: 5) { await app.runtime.isWorking(id) }
        await app.runtime.finishStopping(id)
    }

    /// A return that is slower than the app's limit takes a new handoff back. The app then hands over again.
    func testHandingOverAgainAfterASlowReturn() async throws {
        let app = try makeStopOrder()
        let id = try await app.add()
        for round in 1...2 {
            let handoff = Task { await app.queue.handOver(to: app.transfer) { false } }
            try await Task.sleep(for: .milliseconds(30))
            await app.runtime.finishStopping(id)
            await handoff.value
            let status = await app.status(id)
            XCTAssertEqual(status, .backgroundDownloading, "round \(round)")
            let chunks = try await app.store.fetchChunks(taskID: id, states: nil)
            XCTAssertEqual(chunks.count, 1)
            guard round == 1 else { break }
            await app.queue.reclaimFromBackground(taskIDs: []) // the slow return ends
            try await waitUntil(timeout: 5) { await app.runtime.isWorking(id) }
        }
    }

    func testCancelWhileTheOldWorkerTidiesUpIsKept() async throws {
        let progress = HeldProgressStore(holdsRemove: true)
        let app = try makeStopOrder(progress: progress)
        let id = try await app.add()
        await app.queue.pause(taskID: id)
        await app.runtime.finishStopping(id)
        try await waitUntil(timeout: 5) { await progress.isHeld }
        await app.queue.resume(taskID: id)
        let cancel = Task { await app.queue.cancel(taskID: id) }
        try await Task.sleep(for: .milliseconds(50))
        await progress.release()
        await cancel.value
        try await Task.sleep(for: .milliseconds(100))
        let status = await app.status(id)
        XCTAssertEqual(status, .cancelled)
        let starts = await app.runtime.starts
        XCTAssertEqual(starts, 1)
    }

    func testPausingTwiceLeavesNothingToWaitFor() async throws {
        let app = try makeStopOrder()
        let id = try await app.add()
        await app.queue.pause(taskID: id, reason: .user)
        await app.runtime.finishStopping(id)
        await app.queue.waitForStops { false }
        await app.queue.pause(taskID: id, reason: .user)
        let limit = ContinuousClock.now + .seconds(1)
        await app.queue.waitForStops { ContinuousClock.now >= limit }
        XCTAssertLessThan(ContinuousClock.now, limit)
    }

    /// `setTaskCompleted` follows at once, so the stop has to be saved before this returns.
    func testExpiredContinuedTaskWaitsForTheStop() async throws {
        let app = try makeStopOrder()
        let id = try await app.add()
        await app.queue.cancel(taskID: id)
        let expiration = Task { await app.transfer.handleContinuedTaskExpiration(taskID: id) }
        try await Task.sleep(for: .milliseconds(200))
        await app.runtime.finishStopping(id)
        await expiration.value
        let saved = try await app.store.fetchTask(id: id)
        XCTAssertEqual(saved?.status, .cancelled)
    }
}

private final class ReturnFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Holds the first `snapshot`, or the first `remove`, which is the last thing a stopped worker does.
private actor HeldProgressStore: ProgressStore {
    private let holdsRemove: Bool
    private var held: CheckedContinuation<Void, Never>?
    private var didHold = false
    init(holdsRemove: Bool = false) { self.holdsRemove = holdsRemove }
    var isHeld: Bool { held != nil }
    func release() { held?.resume(); held = nil }
    private func hold() async {
        guard !didHold else { return }
        didHold = true
        await withCheckedContinuation { held = $0 }
    }
    func snapshot() async -> [String: TaskProgress] {
        if !holdsRemove { await hold() }
        return [:]
    }
    func remove(taskID: String) async { if holdsRemove { await hold() } }
    func update(_ progress: TaskProgress) async {}
    func updateBatch(_ items: [TaskProgress]) async {}
    func consumeDirtySnapshot() async -> [String: TaskProgress] { [:] }
}
