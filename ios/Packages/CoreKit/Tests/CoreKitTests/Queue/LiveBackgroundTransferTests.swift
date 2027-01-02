import CryptoKit
import XCTest
@testable import CoreKit

private struct HookedPreferences: PreferencesStore {
    let onLoad: @Sendable () async -> Void
    func load() async -> AppPreferences {
        await onLoad()
        return AppPreferences(saveDestination: .files)
    }
    func save(_ preferences: AppPreferences) async {}
}

final class LiveBackgroundTransferTests: XCTestCase {
    private func saveTestPlan(id: String, part: URL, total: Int64, pre: Int64 = 0,
                              finish: BackgroundFinishPlan? = nil, urls: [String] = [],
                              headers: [String: String] = [:], paths: StoragePaths) throws {
        let stream = BackgroundHandoffStreamMeta(
            streamIndex: 0, urlCandidates: urls, headers: headers, partFilePath: part.path, stateFilePath: part.path + ".vdstate",
            totalBytes: total, preHandoffDownloadedBytes: pre
        )
        try BackgroundHandoffPlanStore.save(BackgroundHandoffPlan(
            taskID: id, totalBytes: total, preHandoffDownloadedBytes: pre, streams: [stream], finish: finish
        ), paths: paths)
    }

    func testBackgroundDeadlineIncludesStalledReconciliation() async throws {
        try await exerciseBackgroundDeadline(stallRead: true)
    }

    func testBackgroundDeadlineDoesNotWaitForInlineWorker() async throws {
        try await exerciseBackgroundDeadline(stallRead: false)
    }

    private func exerciseBackgroundDeadline(stallRead: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths(applicationSupport: root, documents: root, caches: root)
        let store = CountingDownloadStore(wrapping: try GRDBDownloadStore(paths: paths))
        let gate = QueueTestGate()
        if stallRead {
            await store.gateRead(gate)
        } else {
            let id = UUID().uuidString
            let part = root.appendingPathComponent("video.part")
            try Data(count: 4).write(to: part)
            try saveTestPlan(id: id, part: part, total: 4, paths: paths)
            try await store.upsertTask(DownloadTaskRecord(
                id: id, title: "test", platform: "test", optionLabel: "test",
                status: .backgroundDownloading, workDirectory: root.path, totalBytes: 4
            ))
            _ = try await store.replaceChunks(taskID: id, with: [
                BackgroundChunkRecord(id: 0, taskID: id, streamIndex: 0, partFilePath: part.path,
                                      startOffset: 0, endOffset: 4, state: .completed)
            ])
        }
        let transfer = LiveBackgroundTransfer(
            store: store, pythonRuntime: UnsupportedHandoffRuntime(), progressStore: LiveProgressStore(),
            netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
            paths: paths, sessionConfiguration: .ephemeral
        )
        if !stallRead {
            transfer.setReconciliationCompletionHandler { _, inline in
                XCTAssertTrue(inline)
                await gate.holdFirst()
            }
        }
        let fired = expectation(description: "callback before stalled work finishes")
        fired.assertForOverFulfill = true
        let identifier = LiveBackgroundTransfer.defaultSessionIdentifier
        await transfer.handleBackgroundSessionEvents(identifier: identifier) { fired.fulfill() }
        transfer.handleBackgroundSessionFinished(identifier: identifier, timeout: .milliseconds(40))
        await fulfillment(of: [fired], timeout: 2)
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await gate.waiting), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting = await gate.waiting
        XCTAssertTrue(waiting)
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
    }

    func testReconciliationKeepsPlanWhenExpectedRangeIsMissingOrFailed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let store = try GRDBDownloadStore(paths: paths)
        let transfer = LiveBackgroundTransfer(
            store: store, pythonRuntime: UnsupportedHandoffRuntime(), progressStore: LiveProgressStore(),
            netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
            paths: paths, sessionConfiguration: .ephemeral
        )
        let ready = ActorBox<[String]>([])
        transfer.setReconciliationCompletionHandler { ids, _ in await ready.mutate { $0 += ids } }
        for missingRow in [true, false] {
            let id = UUID().uuidString
            let work = paths.workDirectory(forTaskID: id)
            let part = work.appendingPathComponent("video.part")
            try await store.upsertTask(DownloadTaskRecord(
                id: id, title: "test", platform: "test", optionLabel: "test",
                status: .backgroundDownloading, workDirectory: work.path, totalBytes: 8
            ))
            let stream = BackgroundHandoffStreamMeta(
                streamIndex: 0, urlCandidates: [], partFilePath: part.path, stateFilePath: "", totalBytes: 8
            )
            let plan = BackgroundHandoffPlan(taskID: id, totalBytes: 8, streams: [stream])
            try BackgroundHandoffPlanStore.save(plan, paths: paths)
            try Data(count: 4).write(to: part)
            var rows = [BackgroundChunkRecord(id: 0, taskID: id, streamIndex: 0, partFilePath: part.path,
                                              startOffset: 0, endOffset: 4, state: .completed)]
            if !missingRow {
                rows.append(BackgroundChunkRecord(id: 0, taskID: id, streamIndex: 0, partFilePath: part.path,
                                                  startOffset: 4, endOffset: 8, state: .failed))
            }
            _ = try await store.replaceChunks(taskID: id, with: rows)
            let count = try await transfer.reconcilePendingChunks()
            XCTAssertEqual(count, 1)
            XCTAssertEqual(BackgroundHandoffPlanStore.load(taskID: id, paths: paths), plan)
            let callbacks = await ready.value
            XCTAssertTrue(callbacks.isEmpty)
        }
    }

    func testRangeSlicingHonorsMacroChunksAndPositiveCap() {
        let tenMB: Int64 = 10 * 1024 * 1024
        let sixtyFourMB = BackgroundChunkSlicer.defaultMacroChunkBytes

        // Positive `maxChunkBytes` (e.g. YouTube 10 MB) is respected directly without clamping to 8 MB.
        let tenMBRanges = [BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: tenMB)]
        let honored = LiveBackgroundTransfer.sliceRanges(tenMBRanges, maxChunkBytes: tenMB)
        XCTAssertEqual(honored.count, 1)
        XCTAssertEqual(honored[0], BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: tenMB))

        // `maxChunkBytes == 0` uses 64 MB macro-chunks (2.76 GiB = 2,963,527,434 bytes -> 45 slices, each <= 64 MB).
        let twoPointSevenSixGiB: Int64 = 2_963_527_434
        let macroSlices = LiveBackgroundTransfer.sliceRanges(
            [BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: twoPointSevenSixGiB)],
            maxChunkBytes: 0
        )
        XCTAssertEqual(macroSlices.count, 45)
        XCTAssertTrue(macroSlices.allSatisfy { $0.length > 0 && $0.length <= sixtyFourMB })
        XCTAssertEqual(macroSlices.reduce(Int64(0)) { $0 + $1.length }, twoPointSevenSixGiB)

        // Respect smaller chunk sizes (e.g. 256 KB).
        let quarterMB: Int64 = 256 * 1024
        let small = LiveBackgroundTransfer.sliceRanges(
            [BackgroundChunkRange(streamIndex: 1, startOffset: 100, endOffset: 100 + quarterMB * 2 + 17)],
            maxChunkBytes: quarterMB
        )
        XCTAssertEqual(small.count, 3)
        XCTAssertEqual(small[0].length, quarterMB)
        XCTAssertEqual(small[1].length, quarterMB)
        XCTAssertEqual(small[2].length, 17)
    }

    func testRangeRequiresMatchingHTTPStatusBoundsTotalAndIdentity() {
        let url = URL(string: "https://example.invalid")!
        func accepts(_ status: Int, _ range: String?, start: Int64 = 4, end: Int64 = 8,
                     tag: String = "original") -> Bool {
            let meta = ChunkTaskMetadata(chunkID: 1, taskID: "task", streamIndex: 0,
                                         startOffset: start, endOffset: end, expectedTotal: 8,
                                         partFilePath: "", headers: ["If-Match": "original"],
                                         urlCandidates: [], urlIndex: 0)
            var headers = ["ETag": tag]
            headers["Content-Range"] = range
            XCTAssertFalse(meta.accepts(nil))
            return meta.accepts(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
        }
        XCTAssertTrue(accepts(206, "bytes 4-7/8"))
        for range in [nil, "bytes 4-6/8", "bytes 4-7/9", "bytes 4-7/*", "bytes 0-3/8", "bytes 4-7/8 junk"] {
            XCTAssertFalse(accepts(206, range))
        }
        XCTAssertFalse(accepts(206, "bytes 4-7/8", tag: "changed"))
        XCTAssertFalse(accepts(200, nil, start: 0, end: 4))
        XCTAssertFalse(accepts(200, nil))
        XCTAssertTrue(accepts(200, nil, start: 0))
        XCTAssertFalse(accepts(200, "bytes 0-3/8", start: 0))
        XCTAssertFalse(accepts(206, "bytes 0-7/8", start: 0, end: -1))
    }

    func testRepeatedRangeNeverReachesPartOrReconciliation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths(applicationSupport: root.appendingPathComponent("support"),
                                 documents: root.appendingPathComponent("docs"), caches: root.appendingPathComponent("cache"))
        let store = try GRDBDownloadStore(paths: paths)
        let id = "wrong-range"
        let dir = paths.workDirectory(forTaskID: id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let part = dir.appendingPathComponent("media.part")
        let state = dir.appendingPathComponent("media.part.vdstate")
        try Data("ABCD".utf8).write(to: part)
        try VDStateFile.write(.init(total: 8, segments: [.init(start: 0, end: 8, done: 4)]), to: state)
        try await store.upsertTask(DownloadTaskRecord(id: id, title: id, platform: "", optionLabel: "",
                                                      status: .running, workDirectory: dir.path, totalBytes: 8))
        let url = URL(string: "https://cdn.example.test/repeated")!
        RangeMockURLProtocol.register(url: url, data: Data("ABCDWXYZ".utf8))
        defer { RangeMockURLProtocol.unregister(url: url) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RangeMockURLProtocol.self]
        let runtime = HandoffMockPythonRuntime(partURL: part, stateURL: state, streamURL: url, maxChunkBytes: 4)
        let transfer = LiveBackgroundTransfer(store: store, pythonRuntime: runtime, progressStore: LiveProgressStore(),
            netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
            notifier: RecordingNotifier(), paths: paths, sessionConfiguration: config)
        let scheduled = try await transfer.prepareHandoff(taskID: id)
        XCTAssertEqual(scheduled.count, 1)
        for _ in 0..<200 {
            if try await !store.fetchChunks(taskID: id, states: [.failed, .completed]).isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let failed = try await store.fetchChunks(taskID: id, states: [.failed])
        XCTAssertEqual(failed.count, 1)
        _ = try await transfer.reconcilePendingChunks(forTaskID: id)
        XCTAssertEqual(try Data(contentsOf: part), Data("ABCD".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.path))
    }

    /// Required WO-02 verification test:
    /// Constructs a real complete binary payload, writes a partially downloaded `.part` + `.part.vdstate`,
    /// delivers remaining chunk files via real `URLSessionDownloadDelegate` (HTTP 206 Range),
    /// runs `reconcilePendingChunks`, updates `.part.vdstate` via `handoff_import`,
    /// and verifies the reassembled `.part` file matches the original complete file's SHA-256 bit-for-bit.
    func testBackgroundHandoffReconciliationMatchesOriginalSHA256() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-BGHandoff-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = RecordingNotifier()

        let taskID = "bg-sha256-task"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // 1. Generate deterministic 1.2 MB original binary data and record its SHA-256 digest.
        let totalSize = 1_200_000
        var originalBytes = Data(count: totalSize)
        originalBytes.withUnsafeMutableBytes { rawBuffer in
            let ptr = rawBuffer.bindMemory(to: UInt8.self)
            var state: UInt64 = 0x5EED_CAFE_1234_5678
            for i in 0..<totalSize {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                ptr[i] = UInt8((state >> 56) & 0xFF)
            }
        }
        let expectedSHA256 = Self.sha256Hex(of: originalBytes)

        // 2. Write a partial `.part` file pre-sized to `totalSize`:
        //    Already downloaded: [0, 300_000) and [600_000, 750_000).
        //    Remaining gaps:     [300_000, 600_000) and [750_000, 1_200_000).
        let partURL = workDir.appendingPathComponent("video.mp4.part", isDirectory: false)
        let stateURL = workDir.appendingPathComponent("video.mp4.part.vdstate", isDirectory: false)
        var partialData = Data(count: totalSize) // zeroes for missing gaps
        partialData.replaceSubrange(0..<300_000, with: originalBytes.subdata(in: 0..<300_000))
        partialData.replaceSubrange(600_000..<750_000, with: originalBytes.subdata(in: 600_000..<750_000))
        try partialData.write(to: partURL)

        let initialState = VDStateFile.Snapshot(
            total: Int64(totalSize),
            segments: [
                VDStateFile.Segment(start: 0, end: 600_000, done: 300_000),
                VDStateFile.Segment(start: 600_000, end: 1_200_000, done: 150_000)
            ]
        )
        try VDStateFile.write(initialState, to: stateURL)

        // Insert parent task row in GRDB (required by `bg_chunks` FK).
        try await store.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "SHA256 后台交接测试",
            platform: "B站",
            optionLabel: "1080P",
            status: .running,
            workDirectory: workDir.path,
            totalBytes: Int64(totalSize)
        ))

        // 3. Configure mock URLProtocol serving exact HTTP 206 byte ranges from `originalBytes`.
        let mockURL = URL(string: "https://cdn.example.test/video.mp4")!
        RangeMockURLProtocol.register(url: mockURL, data: originalBytes)
        defer { RangeMockURLProtocol.unregister(url: mockURL) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [RangeMockURLProtocol.self]

        // 4. Configure Stub PythonRuntime implementing `handoff_export` and `handoff_import` against `.part.vdstate`.
        let pythonRuntime = HandoffMockPythonRuntime(
            partURL: partURL,
            stateURL: stateURL,
            streamURL: mockURL,
            maxChunkBytes: 200_000 // forces multiple chunks across both gaps
        )

        let transfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: pythonRuntime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            paths: paths,
            sessionConfiguration: sessionConfig
        )

        // 5. Trigger Tier 2 handoff: slices remaining gaps into chunks and downloads via URLSessionDownloadDelegate.
        let scheduledRanges = try await transfer.prepareHandoff(taskID: taskID)
        // Gap 1: 300_000 bytes -> 2 chunks (200k + 100k); Gap 2: 450_000 bytes -> 3 chunks (200k + 200k + 50k).
        XCTAssertEqual(scheduledRanges.count, 5)
        let cancelledIDs = await pythonRuntime.cancelledTaskIDs
        XCTAssertTrue(cancelledIDs.contains(taskID))

        // Wait for URLSessionDownloadDelegate to finish all 5 chunks, stream them into `.part`, and delete `.bin`.
        let deadline = Date().addingTimeInterval(10.0)
        var completedRecords: [BackgroundChunkRecord] = []
        while Date() < deadline {
            completedRecords = try await store.fetchChunks(taskID: taskID, states: [.completed])
            if completedRecords.count == 5 && completedRecords.allSatisfy({ $0.localFilePath == nil }) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(completedRecords.count, 5, "All 5 background chunks should complete via URLSessionDownloadDelegate")

        // Verify each chunk was immediately streamed to `.part` (`localFilePath == nil`) and `.bin` deleted.
        for rec in completedRecords {
            XCTAssertNil(rec.localFilePath, "Completed chunk should be flushed immediately to .part with local_file cleared")
        }
        let bgDir = paths.backgroundChunksDirectory(forTaskID: taskID)
        let leftoverBins = ((try? FileManager.default.contentsOfDirectory(at: bgDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "bin" }
        XCTAssertTrue(leftoverBins.isEmpty, "Temp .bin chunk files must be deleted immediately after streaming flush")

        // Verify cumulative progress includes pre-handoff bytes (450_000) + all 5 background chunks (750_000).
        let progressSnapshot = await progressStore.snapshot()
        let taskProgress = try XCTUnwrap(progressSnapshot[LiveProgressStore.videoKey(for: taskID)])
        XCTAssertEqual(taskProgress.downloadedBytes, Int64(totalSize))
        XCTAssertEqual(taskProgress.totalBytes, Int64(totalSize))
        XCTAssertLessThan(taskProgress.fractionCompleted, 1.0)

        // `.part` already contains the complete reassembled payload before `reconcilePendingChunks` runs.
        XCTAssertEqual(Self.sha256Hex(of: try Data(contentsOf: partURL)), expectedSHA256)

        // 6. Reconcile flushed chunks via batched `handoff_import` to update `.part.vdstate`.
        let reconciled = try await transfer.reconcilePendingChunks(forTaskID: taskID)
        XCTAssertEqual(reconciled, 5)

        // Verify SHA-256 of reconciled `.part` equals SHA-256 of original complete file bit-for-bit!
        let reassembledData = try Data(contentsOf: partURL)
        XCTAssertEqual(reassembledData.count, originalBytes.count)
        let actualSHA256 = Self.sha256Hex(of: reassembledData)
        XCTAssertEqual(actualSHA256, expectedSHA256)

        // Verify `.part.vdstate` has zero remaining ranges after `handoff_import`.
        let updatedState = try VDStateFile.read(at: stateURL)
        XCTAssertTrue(updatedState.isComplete)
        XCTAssertTrue(updatedState.segments.isEmpty)

        // Verify GRDB `bg_chunks` are marked `.reconciled` and the plan remains available to the queue.
        let reconciledRows = try await store.fetchChunks(taskID: taskID, states: [.reconciled])
        XCTAssertEqual(reconciledRows.count, 5)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: BackgroundHandoffPlanStore.planURL(paths: paths, taskID: taskID).path)
        )
    }

    func testTier3FallbackPausesAndNotifiesWhenHandoffUnsupported() async throws {
        let store = try GRDBDownloadStore.inMemory()
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = RecordingNotifier()
        let runtime = UnsupportedHandoffRuntime()

        let transfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: runtime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier
        )

        let pausedBox = ActorBox<[String]>([])
        await transfer.handleAppDidEnterBackground(activeTaskIDs: ["hls-task-1"]) { id in
            await pausedBox.mutate { $0.append(id) }
        }

        let pausedIDs = await pausedBox.value
        XCTAssertEqual(pausedIDs, ["hls-task-1"])
        let bgPausedCount = await notifier.backgroundPausedCount
        XCTAssertEqual(bgPausedCount, 1)
    }

    func testContinuedProcessingRegistersConcreteIdentifierOnceBeforeSubmitAndSkipsWhenRejected() async throws {
        let store = try GRDBDownloadStore.inMemory()
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = RecordingNotifier()

        final class TraceBox: @unchecked Sendable {
            private let lock = NSLock()
            var events: [String] = []
            func append(_ item: String) {
                lock.lock()
                events.append(item)
                lock.unlock()
            }
            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return events
            }
        }

        // Case 1: Registration succeeds -> concrete ID registered once BEFORE submit; retry does not double-register.
        let okTrace = TraceBox()
        let okTransfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: FakePythonRuntime(),
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            continuedTaskRegistrar: { identifier in
                okTrace.append("register:\(identifier)")
                return true
            },
            continuedTaskSubmitter: { identifier, title, _ in
                okTrace.append("submit:\(identifier):\(title)")
            }
        )

        okTransfer.registerContinuedProcessingHandler()
        XCTAssertEqual(okTrace.snapshot(), [], "Must not register literal wildcard identifier at launch")

        await okTransfer.beginContinuedProcessing(taskID: "task-42", title: "Video A")
        await okTransfer.beginContinuedProcessing(taskID: "task-42", title: "Video A")

        let expectedID = "\(LiveBackgroundTransfer.defaultContinuedIdentifierPrefix).task-42"
        XCTAssertEqual(okTrace.snapshot(), [
            "register:\(expectedID)",
            "submit:\(expectedID):Video A",
            "submit:\(expectedID):Video A"
        ])

        // Case 2: Registration returns false -> submit is skipped cleanly so Tier 2/3 fallback takes over without crashing.
        let rejectedTrace = TraceBox()
        let rejectedTransfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: FakePythonRuntime(),
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            continuedTaskRegistrar: { identifier in
                rejectedTrace.append("register:\(identifier)")
                return false
            },
            continuedTaskSubmitter: { identifier, _, _ in
                rejectedTrace.append("submit:\(identifier)")
            }
        )

        await rejectedTransfer.beginContinuedProcessing(taskID: "task-99", title: "Video B")
        XCTAssertEqual(rejectedTrace.snapshot(), [
            "register:\(LiveBackgroundTransfer.defaultContinuedIdentifierPrefix).task-99"
        ])
    }

    /// Regression test for #41:
    /// Entering background for Tier 2 `URLSession` handoff MUST NOT misclassify the cancelled Python
    /// worker as a user cancellation or delete `work/<taskID>/` / `bg_chunks`; and when background
    /// chunks finish (`urlSessionDidFinishEvents`), reconciliation MUST auto-resume the queue to
    /// finish muxing/saving, clean up work artifacts, notify completion, and invoke Apple's completionHandler.
    func testTier2BackgroundHandoffPreservesWorkDirAndCompletesOnSessionFinish() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-P0-41-Handoff-\(UUID().uuidString)", isDirectory: true)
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
        let fullPayload = Data((0..<totalSize).map { UInt8(($0 * 31 + 7) & 0xFF) })
        let mockURL = URL(string: "https://cdn.example.test/p0-41-video.mp4")!
        RangeMockURLProtocol.register(url: mockURL, data: fullPayload)
        defer { RangeMockURLProtocol.unregister(url: mockURL) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [RangeMockURLProtocol.self]

        let runtime = Tier2EndToEndMockRuntime(
            fullPayload: fullPayload,
            initialDownloadedBytes: 16_000,
            streamURL: mockURL,
            maxChunkBytes: 24_000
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

        var media = ParsedMedia(
            id: "p0-41-media",
            key: "BiliBili:BV41",
            title: "后台交接自毁回归测试",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BV41",
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", sizeBytes: Int64(totalSize), tag: "1080P")]
        )
        media.parseOwner = ParseResultOwner(runtime: runtime, key: media.key)
        weak var owner = media.parseOwner
        let task = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        media.parseOwner = .empty
        XCTAssertNotNil(owner)
        let workDir = paths.workDirectory(forTaskID: task.id)

        // Wait until Python has created `.part` + `.part.vdstate` and is actively downloading.
        let startDeadline = Date().addingTimeInterval(5.0)
        while Date() < startDeadline {
            if await runtime.downloadCalls >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let calls = await runtime.downloadCalls
        XCTAssertEqual(calls, 1)

        // Trigger background handoff exactly as AppEnvironment.handleDidEnterBackground() does.
        let tier3PauseCalled = ActorBox<Bool>(false)
        await transfer.handleAppDidEnterBackground(activeTaskIDs: [task.id]) { id in
            await tier3PauseCalled.mutate { $0 = true }
            await queue.pause(taskID: id, reason: .backgroundSuspended)
        }

        // CRITICAL #41 assertions right after handoff:
        // 1. Task MUST remain active as `.backgroundDownloading` (never `.paused` or `.cancelled`).
        let afterHandoff = await queue.tasks().first(where: { $0.id == task.id })
        XCTAssertEqual(afterHandoff?.status, .backgroundDownloading, "Tier 2 handoff must keep task active as .backgroundDownloading, not .paused or .cancelled")
        // 2. Work directory & partial files MUST be preserved.
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir.path), "work/<taskID>/ must not be deleted on handoff")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: workDir.appendingPathComponent("video.mp4.part").path),
            ".part file must remain intact for URLSession reconciliation"
        )
        // 3. `bg_chunks` MUST remain persisted in SQLite.
        let persistedChunks = try await store.fetchChunks(taskID: task.id, states: nil)
        XCTAssertEqual(persistedChunks.count, 2, "48 KB remaining at 24 KB chunk cap should persist 2 bg_chunks")
        // 4. Tier 3 pause fallback and background-paused alert must NOT fire when Tier 2 succeeds.
        let didTier3Pause = await tier3PauseCalled.value
        XCTAssertFalse(didTier3Pause)
        let bgPaused = await notifier.backgroundPausedCount
        XCTAssertEqual(bgPaused, 0)

        // Wait for URLSessionDownloadDelegate to deliver both chunks into `work/<id>/bg/`.
        let chunkDeadline = Date().addingTimeInterval(10.0)
        while Date() < chunkDeadline {
            let doneChunks = try await store.fetchChunks(taskID: task.id, states: [.completed])
            if doneChunks.count == 2 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let completedChunks = try await store.fetchChunks(taskID: task.id, states: [.completed])
        XCTAssertEqual(completedChunks.count, 2)

        // Simulate iOS background URLSession completion callback (`urlSessionDidFinishEvents`).
        let sessionHandlerFired = ActorBox<Bool>(false)
        let taskDoneWhenHandlerFired = ActorBox<Bool>(false)
        await transfer.handleBackgroundSessionEvents(identifier: LiveBackgroundTransfer.defaultSessionIdentifier) {
            Task {
                let status = await queue.tasks().first(where: { $0.id == task.id })?.status
                await taskDoneWhenHandlerFired.mutate { $0 = (status == .done) }
                await sessionHandlerFired.mutate { $0 = true }
            }
        }
        transfer.handleBackgroundSessionFinished(identifier: LiveBackgroundTransfer.defaultSessionIdentifier)

        let finishDeadline = Date().addingTimeInterval(10.0)
        while Date() < finishDeadline {
            if await sessionHandlerFired.value { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let fired = await sessionHandlerFired.value
        XCTAssertTrue(fired, "System background completionHandler must be invoked")
        let doneBeforeCallback = await taskDoneWhenHandlerFired.value
        XCTAssertTrue(doneBeforeCallback, "Task must finish saving before background session completionHandler fires")

        let finalTasks = await queue.tasks()
        let finalRecord = try XCTUnwrap(finalTasks.first(where: { $0.id == task.id }))
        XCTAssertEqual(finalRecord.status, .done)
        XCTAssertNil(owner)
        XCTAssertNotNil(finalRecord.savedURI)
        let savedURL = try XCTUnwrap(finalRecord.savedURI.flatMap(URL.init(string:)))
        let savedBytes = try Data(contentsOf: savedURL)
        XCTAssertEqual(savedBytes, fullPayload, "Saved file must match full original payload bit-for-bit")

        let completedNotifs = await notifier.completedTaskIDs
        XCTAssertEqual(completedNotifs, [task.id], "Completion notification must be posted after background finish")
        let history = await library.recentDownloads(limit: 10)
        XCTAssertEqual(history.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.path), "Work dir must be cleaned up after .done")
    }

    /// The first of four parts is half done when the app opens; the others have not begun.
    private func exerciseOpeningTheAppDuringAPart(
        trickleMs: Int, stall: Duration = .seconds(10), _ body: (LiveDownloadQueue, LiveBackgroundTransfer, LiveProgressStore, URL, ActorBox<Int>) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CoreKit-Started-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths(applicationSupport: root.appendingPathComponent("s"), documents: root.appendingPathComponent("d"),
                                 caches: root.appendingPathComponent("c"))
        let store = try GRDBDownloadStore(paths: paths)
        let progress = LiveProgressStore()
        let guardOpen = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        relaunchGuard = guardOpen
        defer { relaunchGuard = nil }
        let payload = Data((0..<32_000).map { UInt8(($0 * 17 + 3) & 0xFF) })
        let url = try XCTUnwrap(URL(string: "https://cdn.example.test/rest-\(trickleMs)-trickle-\(UUID().uuidString).mp4"))
        RangeMockURLProtocol.register(url: url, data: payload, delayMs: trickleMs, holdFromRequestIndex: 1, sendsHalfFirst: true)
        defer { RangeMockURLProtocol.unregister(url: url) }
        let imports = ActorBox(0)
        let runtime = Tier2EndToEndMockRuntime(fullPayload: payload, initialDownloadedBytes: 8_000, streamURL: url, maxChunkBytes: 6_000) {
            await imports.mutate { $0 += 1 }
        }
        let transfer = LiveBackgroundTransfer(
            store: store, pythonRuntime: runtime, progressStore: progress, netGuard: guardOpen, notifier: RecordingNotifier(),
            paths: paths, sessionConfiguration: Self.mockSession())
        transfer.partTiming = (.milliseconds(100), .milliseconds(50), stall)
        let queue = LiveDownloadQueue(
            store: store, progressStore: progress, pythonRuntime: runtime,
            mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend()), library: FakeLibrary(),
            backgroundTransfer: transfer, netGuard: guardOpen, preferencesStore: FakePreferencesStore(), paths: paths,
            notifier: RecordingNotifier())
        var media = ParsedMedia(
            id: "m", key: "BiliBili:BV41", title: "t", platform: "B站", sourceURL: "https://www.bilibili.com/video/BV41",
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", sizeBytes: 32_000, tag: "1080P")])
        media.parseOwner = ParseResultOwner(runtime: runtime, key: media.key)
        _ = try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags())
        while await runtime.downloadCalls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        await queue.handOver(to: transfer) { false }
        try await waitForStatus(.backgroundDownloading, in: queue)
        for _ in 0..<200 where await !transfer.sessionTasks().contains(where: { $0.countOfBytesReceived > 0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        await Self.openApp(queue, transfer)
        try await body(queue, transfer, progress, url, imports)
    }

    func testOpeningTheAppFinishesAStartedPartBeforeTheForegroundTakesOver() async throws {
        try await exerciseOpeningTheAppDuringAPart(trickleMs: 1_500) { queue, transfer, progress, url, imports in
            try await Task.sleep(for: .milliseconds(400))
            let status = await queue.tasks().first?.status
            XCTAssertEqual(status, .backgroundDownloading)
            let states = await transfer.sessionTasks().map(\.state)
            XCTAssertEqual(states.filter { $0 == .running }.count, 1, "Nothing new may start")
            let shown = await progress.snapshot().values.first?.downloadedBytes
            XCTAssertEqual(shown, 11_000)
            try await waitForStatus(.running, in: queue)
            let imported = await imports.value
            XCTAssertEqual(imported, 1, "The part under way must be kept")
            XCTAssertEqual(RangeMockURLProtocol.metrics(for: url).totalRequests, 4)
        }
    }

    func testAStartedPartThatStallsDoesNotHoldUpTheForeground() async throws {
        try await exerciseOpeningTheAppDuringAPart(trickleMs: 20_000, stall: .milliseconds(300)) { queue, _, _, _, imports in
            try await waitForStatus(.running, in: queue)
            let imported = await imports.value
            XCTAssertEqual(imported, 0)
        }
    }

    func testLeavingAgainGoesOnWithAllParts() async throws {
        try await exerciseOpeningTheAppDuringAPart(trickleMs: 1_500) { queue, transfer, _, _, _ in
            try await Task.sleep(for: .milliseconds(400))
            await queue.handOver(to: transfer) { false }
            let states = await transfer.sessionTasks().map(\.state)
            XCTAssertEqual(states, Array(repeating: .running, count: 4))
            try await Task.sleep(for: .milliseconds(1_500))
            let status = await queue.tasks().first?.status
            XCTAssertEqual(status, .backgroundDownloading, "The app is away, so the system keeps the task")
            let id = await queue.tasks().first?.id
            await queue.cancel(taskID: try XCTUnwrap(id))
        }
    }

    func testLeavingAgainFollowsTheNewMobileDataSetting() async throws {
        try await exerciseOpeningTheAppDuringAPart(trickleMs: 3_000) { queue, transfer, _, _, _ in
            try await Task.sleep(for: .milliseconds(300))
            await relaunchGuard?.setPolicy(.wifiOnly)
            await queue.handOver(to: transfer) { false }
            try await Task.sleep(for: .milliseconds(200)) // the replaced requests are gone
            let allowed = await transfer.sessionTasks().filter { $0.state == .running }.map { $0.originalRequest?.allowsCellularAccess }
            XCTAssertEqual(allowed, Array(repeating: false, count: 4))
            let id = await queue.tasks().first?.id
            await queue.cancel(taskID: try XCTUnwrap(id))
        }
    }

    func testPausingWhileAStartedPartIsFinishedWins() async throws {
        try await exerciseOpeningTheAppDuringAPart(trickleMs: 1_000) { queue, transfer, _, _, _ in
            try await Task.sleep(for: .milliseconds(300))
            let id = await queue.tasks().first?.id
            await queue.pause(taskID: try XCTUnwrap(id), reason: .user)
            try await Task.sleep(for: .milliseconds(1_200))
            let paused = await queue.tasks().first
            XCTAssertEqual(paused?.status, .paused)
            XCTAssertEqual(paused?.downloadedBytes, 8_000, "The stopped part does not count")
            let left = await transfer.sessionTasks().filter { $0.state == .running }.count
            XCTAssertEqual(left, 0)
        }
    }

    /// Cold launch may finish assembling local bytes, but cannot select media through the old handle.
    func testRecoverAfterLaunchPreservesReconciledBackgroundTaskForReselection() async throws {
        try await exerciseRelaunchAfterBackgroundFinish(finish: nil, saves: false)
    }

    func testRelaunchSavesBackgroundDownloadOnlyWhenEverythingMatches() async throws {
        func plan(title: String = "重启后自动收尾任务", key: String = "BiliBili:BVLaunch", index: Int = 0,
                  name: String = "video.mp4", size: Int64 = 32_000, audio: Int64? = nil) -> BackgroundFinishPlan {
            BackgroundFinishPlan(videoKey: key, title: title, tag: "1080P", index: index, audioOnly: false,
                                 extractAudio: false, gifMaxBytes: nil, files: [.init(name: name, size: size)]
                                    + (audio.map { [.init(name: "audio.m4a", size: $0)] } ?? []))
        }
        try await exerciseRelaunchAfterBackgroundFinish(finish: plan(), saves: true)
        // The audio stream was complete before the handoff, so it has no chunks.
        try await exerciseRelaunchAfterBackgroundFinish(finish: plan(audio: 5), saves: true)
        for wrong in [plan(title: "别的标题"), plan(key: "BiliBili:BVOther"), plan(index: 1),
                      plan(name: "missing.mp4"), plan(name: "../video.mp4"), plan(size: 31_999), plan(audio: 6)] {
            try await exerciseRelaunchAfterBackgroundFinish(finish: wrong, saves: false)
        }
    }

    private var deliverLastPart: (() async throws -> Void)?
    private var partFile: URL?
    /// A new queue on the same saved data, as after a restart; the test puts it into `relaunched`.
    private var makeApp: (() -> (LiveDownloadQueue, LiveBackgroundTransfer))?
    private var relaunched: LiveDownloadQueue?
    private var relaunchGuard: LiveNetGuard?
    /// How often the last parts were asked for so far.
    private var lastPartRequests: (() -> Int)?

    private static let matchingFinish = BackgroundFinishPlan(
        videoKey: "BiliBili:BVLaunch", title: "重启后自动收尾任务", tag: "1080P", index: 0, audioOnly: false,
        extractAudio: false, gifMaxBytes: nil,
        files: [.init(name: "video.mp4", size: 32_000), .init(name: "audio.m4a", size: 5)])

    /// The app opens while a background wake is still merging.
    func testOpeningTheAppDuringABackgroundMergeKeepsTheResult() async throws {
        let (merging, release) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        try await exerciseRelaunchAfterBackgroundFinish(finish: Self.matchingFinish, saves: true, onMerge: {
            merging.continuation.yield()
            for await _ in release.stream { break }
        }, launch: { queue, transfer in
            _ = try await transfer.reconcilePendingChunks(forTaskID: "bg-launch-task")
            let wake = Task {
                await queue.resumeAfterBackgroundReconciliation(taskIDs: ["bg-launch-task"], waitForCompletion: true)
            }
            for await _ in merging.stream { break }
            await queue.recoverAfterLaunch()
            let status = await queue.tasks().first?.status
            XCTAssertEqual(status, .merging)
            release.continuation.yield()
            await wake.value
        })
    }

    func testPausingAFinishedBackgroundDownloadKeepsWhatItNeedsToFinish() async throws {
        try await exerciseRelaunchAfterBackgroundFinish(
            finish: Self.matchingFinish, saves: true, inlineLimit: 1, launch: { queue, transfer in
                _ = try await transfer.reconcilePendingChunks(forTaskID: "bg-launch-task")
                await queue.resumeAfterBackgroundReconciliation(taskIDs: ["bg-launch-task"], waitForCompletion: true)
                var status = await queue.tasks().first?.status
                XCTAssertEqual(status, .backgroundDownloading)
                await queue.pauseAll(reason: .meteredNetwork)
                status = await queue.tasks().first?.status
                XCTAssertEqual(status, .paused)
                await queue.resumeHeldByNetwork()
            })
    }

    /// The user leaves the app while the finished download still waits for its turn.
    func testLeavingTheAppDoesNotTouchAFinishedBackgroundDownload() async throws {
        let (waiting, release) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        try await exerciseRelaunchAfterBackgroundFinish(finish: Self.matchingFinish, saves: true, onLoadPreferences: {
            waiting.continuation.yield()
            for await _ in release.stream {}
        }, launch: { queue, transfer in
            let start = Task { await queue.recoverAfterLaunch() }
            for await _ in waiting.stream { break }
            await queue.handOver(to: transfer) { false }
            let status = await queue.tasks().first?.status
            XCTAssertEqual(status, .queued)
            release.continuation.finish()
            await start.value
        })
    }

    /// The last part arrived while the task waited for its turn, and nothing has put the parts together yet.
    func testLeavingTheAppPutsAFinishedBackgroundDownloadTogether() async throws {
        let (waiting, release) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        try await exerciseRelaunchAfterBackgroundFinish(finish: Self.matchingFinish, saves: true, onLoadPreferences: {
            waiting.continuation.yield()
            for await _ in release.stream {}
        }, launch: { queue, transfer in
            await queue.resumeAfterBackgroundReconciliation(taskIDs: ["bg-launch-task"], waitForCompletion: true)
            let start = Task { await queue.reclaimFromBackground(taskIDs: ["bg-launch-task"]) }
            for await _ in waiting.stream { break }
            await queue.handOver(to: transfer) { false }
            let status = await queue.tasks().first?.status
            XCTAssertEqual(status, .queued)
            release.continuation.finish()
            await start.value
        })
    }

    func testRelaunchCutsTheClipFromAFinishedBackgroundDownload() async throws {
        try await exerciseRelaunchAfterBackgroundFinish(
            finish: Self.matchingFinish, saves: true, clip: TimeRangeSeconds(start: 1, end: 3))
    }

    /// After a restart the user resumed the task and left again before its turn came. The system went on with it, and
    /// the last part arrives just before the user opens the app, so nothing has put the parts together yet.
    private func exerciseLastPartJustBeforeOpening(
        finish: BackgroundFinishPlan? = LiveBackgroundTransferTests.matchingFinish, saves: Bool = true,
        freeSpace: @escaping LiveDownloadQueue.AvailableDiskSpaceProvider = { _ in nil },
        onImport: @escaping @Sendable () async -> Void = {},
        onMerge: @escaping @Sendable () async -> Void = {},
        pausesInQueue: Bool = false,
        open: (LiveDownloadQueue, LiveBackgroundTransfer) async throws -> Void = { await LiveBackgroundTransferTests.openApp($0, $1) }
    ) async throws {
        let (waiting, release) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        let holds = ActorBox(false)
        try await exerciseRelaunchAfterBackgroundFinish(
            finish: finish, saves: saves, lastPartIsLate: true, freeSpace: freeSpace, onImport: onImport, onMerge: onMerge,
            onLoadPreferences: {
                guard await holds.value else { return }
                waiting.continuation.yield()
                for await _ in release.stream {}
            }, launch: { queue, transfer in
                await queue.recoverAfterLaunch()
                await holds.mutate { $0 = true }
                let resume = Task { await queue.resume(taskID: "bg-launch-task") }
                for await _ in waiting.stream { break }
                if pausesInQueue { await queue.pause(taskID: "bg-launch-task", reason: .user) }
                await queue.handOver(to: transfer) { false }
                let status = await queue.tasks().first?.status
                XCTAssertEqual(status, pausesInQueue ? .paused : .backgroundDownloading)
                await holds.mutate { $0 = false }
                release.continuation.finish()
                await resume.value
                try await XCTUnwrap(deliverLastPart)()
                try await open(queue, transfer)
            })
    }

    /// What the app does each time it becomes active.
    private static func openApp(_ queue: LiveDownloadQueue, _ transfer: LiveBackgroundTransfer) async {
        await queue.reclaimFromBackground(taskIDs: await transfer.reclaimAllToForeground())
        _ = try? await transfer.reconcilePendingChunks()
    }

    private struct Ended: Error {}

    private static func mockSession() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeMockURLProtocol.self]
        return configuration
    }

    /// After a restart the system still has to download the last part, which takes `delayMs`.
    private func exerciseUnfinishedDownloadAfterRestart(
        delayMs: Int = 300, answers: [String] = ["works"], parts: Int = 1, taps: Int = 1,
        open: (LiveDownloadQueue, LiveBackgroundTransfer) async throws -> Void = { _, _ in }
    ) async throws {
        let payload = Data((0..<32_000).map { UInt8(($0 * 17 + 3) & 0xFF) })
        let urls = try answers.map { answer in
            try XCTUnwrap(URL(string: "https://cdn.example.test/rest-\(delayMs)-\(answer)-\(UUID().uuidString).mp4"))
        }
        for (url, answer) in zip(urls, answers) {
            RangeMockURLProtocol.register(url: url, data: answer == "works" ? payload : payload.prefix(100), delayMs: delayMs,
                                          error: answer == "cancelled" ? .cancelled : nil)
        }
        lastPartRequests = { urls.reduce(0) { $0 + RangeMockURLProtocol.metrics(for: $1).totalRequests } }
        defer {
            lastPartRequests = nil
            urls.forEach(RangeMockURLProtocol.unregister)
        }
        try await exerciseRelaunchAfterBackgroundFinish(
            finish: Self.matchingFinish, saves: true, lastPartURLs: urls, lastPartCount: parts, launch: { queue, transfer in
                await queue.recoverAfterLaunch()
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<taps { group.addTask { await queue.resume(taskID: "bg-launch-task") } }
                }
                try await open(queue, transfer)
            })
    }

    private func waitForStatus(_ status: DownloadStatus, in queue: LiveDownloadQueue) async throws {
        for _ in 0..<200 {
            if await queue.tasks().first?.status == status { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        let record = await queue.tasks().first
        XCTAssertEqual(record?.status, status, record?.errorMessage ?? "")
    }

    func testAnUnfinishedSystemDownloadGoesOnAfterARestartAndIsSaved() async throws {
        try await exerciseUnfinishedDownloadAfterRestart(open: { queue, _ in
            let status = await queue.tasks().first?.status
            XCTAssertEqual(status, .backgroundDownloading)
        })
        // The last part arrives while the queue still takes the task over.
        for _ in 0..<5 {
            try await exerciseUnfinishedDownloadAfterRestart(delayMs: 0)
            try await exerciseUnfinishedDownloadAfterRestart(delayMs: 0, parts: 16)
        }
        // The user taps several times.
        for delay in stride(from: 0, through: 50, by: 10) {
            try await exerciseUnfinishedDownloadAfterRestart(delayMs: delay, parts: 2, taps: 3)
        }
        // Parts end one by one while the user opens the app several times.
        try await exerciseUnfinishedDownloadAfterRestart(delayMs: 40, parts: 16, open: { queue, transfer in
            for _ in 0..<10 {
                await Self.openApp(queue, transfer)
                try await Task.sleep(for: .milliseconds(7))
            }
        })
        // The first address no longer works.
        try await exerciseUnfinishedDownloadAfterRestart(delayMs: 20, answers: ["broken", "works"], parts: 8)
        // The user leaves again and comes back before or after the last part arrives.
        for awayMs in [0, 900] {
            try await exerciseUnfinishedDownloadAfterRestart(open: { queue, transfer in
                await queue.handOver(to: transfer) { false }
                try await Task.sleep(for: .milliseconds(awayMs))
                let status = await queue.tasks().first?.status
                XCTAssertEqual(status, .backgroundDownloading, "away \(awayMs) ms")
                await Self.openApp(queue, transfer)
            })
        }
    }

    func testADownloadTheSystemCannotFinishAsksForANewParse() async throws {
        for answer in ["broken", "cancelled"] { // iOS may also cancel it later
            do {
                try await exerciseUnfinishedDownloadAfterRestart(answers: [answer], open: { queue, _ in
                    try await waitForStatus(.failed, in: queue)
                    let message = await queue.tasks().first?.errorMessage
                    XCTAssertEqual(message?.contains("重新解析"), true)
                    throw Ended()
                })
            } catch is Ended {}
        }
        // iOS dropped the download, for example because the user closed the app in the app switcher.
        do {
            try await exerciseRelaunchAfterBackgroundFinish(
                finish: Self.matchingFinish, saves: true, lastPartIsLate: true, launch: { queue, _ in
                    await queue.recoverAfterLaunch()
                    await queue.resume(taskID: "bg-launch-task")
                    try await waitForStatus(.failed, in: queue)
                    throw Ended()
                })
        } catch is Ended {}
    }

    func testAPlanWithALoginFromAnOlderVersionAsksForNothingMore() async throws {
        let url = try XCTUnwrap(URL(string: "https://cdn.example.test/old-login-\(UUID().uuidString).mp4"))
        RangeMockURLProtocol.register(url: url, data: Data(count: 32_000), delayMs: 0)
        defer { RangeMockURLProtocol.unregister(url: url) }
        do {
            try await exerciseRelaunchAfterBackgroundFinish(
                finish: Self.matchingFinish, saves: true, lastPartURLs: [url], headers: ["Cookie": "session=fake"],
                launch: { queue, _ in
                    await queue.recoverAfterLaunch()
                    await queue.resume(taskID: "bg-launch-task")
                    try await waitForStatus(.failed, in: queue)
                    let message = await queue.tasks().first?.errorMessage
                    XCTAssertEqual(message?.contains("重新解析"), true)
                    throw Ended()
                })
        } catch is Ended {}
        XCTAssertEqual(RangeMockURLProtocol.metrics(for: url).totalRequests, 0)
    }

    #if canImport(Darwin)
    /// The only relaunch test with a real background session, under its own name. Another process answers for it, which
    /// can take minutes on a busy Mac, so this says nothing about speed.
    func testARealBackgroundSessionWithoutTasksHasNothingToGoOnWith() async throws {
        let session = URLSessionConfiguration.background(withIdentifier: "linkdownloader.tests.\(UUID().uuidString)")
        do {
            try await exerciseRelaunchAfterBackgroundFinish(
                finish: Self.matchingFinish, saves: true, lastPartIsLate: true, session: session, launch: { _, transfer in
                    let goesOn = await transfer.continueSystemDownload(taskID: "bg-launch-task")
                    XCTAssertFalse(goesOn)
                    throw Ended()
                })
        } catch is Ended {}
    }
    #endif

    func testStoppingAContinuedSystemDownloadWins() async throws {
        for cancels in [true, false] {
            do {
                try await exerciseUnfinishedDownloadAfterRestart(open: { queue, transfer in
                    if cancels { await queue.cancel(taskID: "bg-launch-task") }
                    else { await queue.pause(taskID: "bg-launch-task", reason: .user) }
                    try await Task.sleep(for: .milliseconds(600))
                    await Self.openApp(queue, transfer)
                    try await waitForStatus(cancels ? .cancelled : .paused, in: queue)
                    throw Ended()
                })
            } catch is Ended {}
        }
    }

    /// Wi-Fi drops, or the user pauses, while the app is open. The selection is gone, so only the system can go on.
    func testPausingAContinuedSystemDownloadKeepsIt() async throws {
        for byUser in [false, true] {
            for (parts, waitMs) in [(1, 0), (8, 0), (8, 450)] { // the last one has finished parts already
                try await exerciseUnfinishedDownloadAfterRestart(delayMs: 300, parts: parts, open: { queue, transfer in
                    try await Task.sleep(for: .milliseconds(waitMs))
                    let netGuard = try XCTUnwrap(relaunchGuard)
                    if !byUser { // without this, a download whose last part arrives meanwhile may be saved at once
                        await netGuard.setPolicy(.wifiOnly)
                        await netGuard.simulatePathState(.cellular)
                    }
                    if byUser { await queue.pause(taskID: "bg-launch-task", reason: .user) }
                    else { await queue.pauseAll(reason: .meteredNetwork) }
                    let asked = try XCTUnwrap(lastPartRequests)()
                    try await Task.sleep(for: .milliseconds(700))
                    await Self.openApp(queue, transfer) // must not wake it up
                    let paused = await queue.tasks().first
                    XCTAssertEqual(paused?.status, .paused, "byUser \(byUser), \(parts) parts, after \(waitMs) ms")
                    XCTAssertEqual(paused?.heldByNetwork, !byUser)
                    XCTAssertEqual(lastPartRequests?(), asked, "a paused download must not ask for more")
                    if !byUser { await netGuard.simulatePathState(.wifi) }
                    if byUser { await queue.resume(taskID: "bg-launch-task") } else { await queue.resumeHeldByNetwork() }
                    try await waitForStatus(.done, in: queue)
                    // Only parts that were under way may be asked for again.
                    XCTAssertLessThanOrEqual(lastPartRequests?() ?? .max, parts + 4)
                })
            }
        }
    }

    /// The setting for mobile data changes during the pause. iOS must not go on with the old permission.
    func testAHeldSystemDownloadFollowsTheNewMobileDataSetting() async throws {
        try await exerciseUnfinishedDownloadAfterRestart(delayMs: 1_000, parts: 8, open: { queue, transfer in
            let netGuard = try XCTUnwrap(relaunchGuard)
            func permissions() async -> Set<Bool> {
                Set(await transfer.sessionTasks().filter { $0.state == .running }
                    .compactMap { $0.originalRequest?.allowsCellularAccess })
            }
            var allowed = await permissions()
            XCTAssertEqual(allowed, [true])
            for policy in [MeteredNetworkPolicy.wifiOnly, .allow] {
                await queue.pauseAll(reason: .meteredNetwork)
                allowed = await permissions()
                XCTAssertEqual(allowed, [])
                await netGuard.setPolicy(policy)
                await queue.resumeHeldByNetwork()
                allowed = await permissions()
                XCTAssertEqual(allowed, [policy == .allow])
            }
        })
    }

    /// Wi-Fi drops while the opened app takes a running system download over.
    func testANetworkPauseDuringOpeningTheAppHoldsTheSystemDownload() async throws {
        for _ in 0..<5 {
            try await exerciseUnfinishedDownloadAfterRestart(delayMs: 300, parts: 8, open: { queue, transfer in
                let opening = Task { await Self.openApp(queue, transfer) }
                await Task.yield()
                await queue.pauseAll(reason: .meteredNetwork)
                await opening.value
                let status = await queue.tasks().first?.status
                let running = await transfer.sessionTasks().filter { $0.state == .running }.count
                if status == .paused {
                    XCTAssertEqual(running, 0)
                    await queue.resumeHeldByNetwork()
                }
            })
        }
    }

    /// Wi-Fi comes back only for a moment: it is gone again before the download is under way.
    func testWiFiDroppingWhileASystemDownloadIsContinuedHoldsItAgain() async throws {
        try await exerciseUnfinishedDownloadAfterRestart(delayMs: 300, parts: 8, open: { queue, _ in
            await queue.pauseAll(reason: .meteredNetwork)
            let netGuard = try XCTUnwrap(relaunchGuard)
            await netGuard.setPolicy(.wifiOnly)
            await netGuard.simulatePathState(.cellular)
            await queue.resumeHeldByNetwork()
            let asked = lastPartRequests?()
            try await Task.sleep(for: .milliseconds(700))
            let held = await queue.tasks().first
            XCTAssertEqual(held?.status, .paused)
            XCTAssertEqual(held?.heldByNetwork, true)
            XCTAssertEqual(lastPartRequests?(), asked)
            await netGuard.simulatePathState(.wifi)
            await queue.resumeHeldByNetwork()
        })
    }

    /// The user pauses, resumes and pauses again at once. The last tap counts.
    func testPausingWhileASystemDownloadIsContinuedHoldsIt() async throws {
        for resumesAgain in [false, true] {
            try await exerciseUnfinishedDownloadAfterRestart(delayMs: 300, parts: 8, open: { queue, _ in
                await queue.pause(taskID: "bg-launch-task", reason: .user)
                let resume = Task { await queue.resume(taskID: "bg-launch-task") }
                while await queue.tasks().first?.flags.pausedByUser == true { await Task.yield() } // it has begun
                await queue.pause(taskID: "bg-launch-task", reason: .user)
                if resumesAgain { await queue.resume(taskID: "bg-launch-task") }
                await resume.value
                if resumesAgain { return }
                let asked = lastPartRequests?()
                try await Task.sleep(for: .milliseconds(700))
                let status = await queue.tasks().first?.status
                XCTAssertEqual(status, .paused)
                XCTAssertEqual(lastPartRequests?(), asked)
                await queue.resume(taskID: "bg-launch-task")
            })
        }
    }

    func testOpeningTheAppSavesADownloadWhoseLastPartJustArrived() async throws {
        try await exerciseLastPartJustBeforeOpening()
        try await exerciseLastPartJustBeforeOpening(finish: nil, saves: false) // saved by an older version
        let wrong = BackgroundFinishPlan(
            videoKey: "BiliBili:BVLaunch", title: "重启后自动收尾任务", tag: "1080P", index: 0, audioOnly: false,
            extractAudio: false, gifMaxBytes: nil, files: [.init(name: "video.mp4", size: 31_999)])
        try await exerciseLastPartJustBeforeOpening(finish: wrong, saves: false)
    }

    /// The system reports the finished download while the opened app is already putting it together, and the reverse.
    func testOpeningTheAppAndTheSystemEventFinishTheDownloadOnce() async throws {
        for eventFirst in [true, false] {
            let (importing, release) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
            let merges = ActorBox(0)
            try await exerciseLastPartJustBeforeOpening(onImport: {
                importing.continuation.yield()
                for await _ in release.stream {}
            }, onMerge: { await merges.mutate { $0 += 1 } }, open: { queue, transfer in
                let event: @Sendable () async -> Void = { _ = try? await transfer.reconcilePendingChunks() }
                let open: @Sendable () async -> Void = { await Self.openApp(queue, transfer) }
                let first = Task { await (eventFirst ? event : open)() }
                for await _ in importing.stream { break }
                let second = Task { await (eventFirst ? open : event)() }
                try await Task.sleep(for: .milliseconds(200))
                release.continuation.finish()
                await first.value
                await second.value
            })
            let count = await merges.value
            XCTAssertEqual(count, 1)
        }
    }

    func testUserPauseWinsAfterARestart() async throws {
        let check: (LiveDownloadQueue, LiveBackgroundTransfer) async throws -> Void = { [self] queue, transfer in
            await queue.pause(taskID: "bg-launch-task", reason: .user)
            await Self.openApp(queue, transfer)
            var status = await queue.tasks().first?.status
            XCTAssertEqual(status, .paused)
            let app = try XCTUnwrap(makeApp)()
            relaunched = app.0
            await app.0.recoverAfterLaunch()
            await Self.openApp(app.0, app.1)
            try await Task.sleep(for: .milliseconds(100))
            status = await app.0.tasks().first?.status
            XCTAssertEqual(status, .paused)
            await app.0.resume(taskID: "bg-launch-task") // nothing is lost
        }
        try await exerciseLastPartJustBeforeOpening(open: check)
        try await exerciseLastPartJustBeforeOpening(pausesInQueue: true, open: check)
        // A large download that waits for the user to open the app.
        try await exerciseRelaunchAfterBackgroundFinish(
            finish: Self.matchingFinish, saves: true, inlineLimit: 1, launch: { queue, transfer in
                _ = try await transfer.reconcilePendingChunks(forTaskID: "bg-launch-task")
                await queue.resumeAfterBackgroundReconciliation(taskIDs: ["bg-launch-task"], waitForCompletion: true)
                try await check(queue, transfer)
            })
    }

    /// The parts can't be put together, as on a full disk. A folder in place of the part file makes every write fail.
    func testPartsThatCannotBePutTogetherYetAreKept() async throws {
        for pauses in [false, true] {
            try await exerciseLastPartJustBeforeOpening(open: { queue, transfer in
                let part = try XCTUnwrap(partFile)
                let aside = part.appendingPathExtension("aside")
                try FileManager.default.moveItem(at: part, to: aside)
                try FileManager.default.createDirectory(at: part, withIntermediateDirectories: false)
                if pauses { await queue.pauseAll(reason: .meteredNetwork) } else { await Self.openApp(queue, transfer) }
                for _ in 0..<200 {
                    if await queue.tasks().first?.status == (pauses ? .paused : .failed) { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                try FileManager.default.removeItem(at: part)
                try FileManager.default.moveItem(at: aside, to: part)
                if pauses { await queue.resumeHeldByNetwork() } else { await queue.retry(taskID: "bg-launch-task") }
            })
        }
    }

    func testStoppingWhileTheOpenedAppPutsThePartsTogetherWins() async throws {
        for cancels in [true, false] {
            let (importing, release) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
            let merges = ActorBox(0)
            do {
                try await exerciseLastPartJustBeforeOpening(onImport: {
                    importing.continuation.yield()
                    for await _ in release.stream {}
                }, onMerge: { await merges.mutate { $0 += 1 } }, open: { queue, transfer in
                    let opening = Task { await Self.openApp(queue, transfer) }
                    for await _ in importing.stream { break }
                    let stop = Task {
                        if cancels { await queue.cancel(taskID: "bg-launch-task") }
                        else { await queue.pause(taskID: "bg-launch-task", reason: .user) }
                    }
                    try await Task.sleep(for: .milliseconds(100))
                    release.continuation.finish()
                    await opening.value
                    await stop.value
                    await Self.openApp(queue, transfer)
                    try await Task.sleep(for: .milliseconds(100))
                    let status = await queue.tasks().first?.status
                    XCTAssertEqual(status, cancels ? .cancelled : .paused)
                    throw Ended()
                })
            } catch is Ended {}
            let count = await merges.value
            XCTAssertEqual(count, 0)
        }
    }

    func testLeavingTheAppDuringTheMergeKeepsTheResult() async throws {
        let (merging, release) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        try await exerciseLastPartJustBeforeOpening(onMerge: {
            merging.continuation.yield()
            for await _ in release.stream {}
        }, open: { queue, transfer in
            await Self.openApp(queue, transfer)
            for await _ in merging.stream { break }
            await queue.handOver(to: transfer) { false }
            await Self.openApp(queue, transfer)
            let status = await queue.tasks().first?.status
            XCTAssertEqual(status, .merging)
            release.continuation.finish()
        })
    }

    func testFullDiskKeepsTheFinishedPartsForARetry() async throws {
        let isFull = NSLock() // locked while the disk is full
        isFull.lock()
        try await exerciseLastPartJustBeforeOpening(freeSpace: { _ in
            guard isFull.try() else { return 0 }
            isFull.unlock()
            return nil
        }, open: { queue, transfer in
            await Self.openApp(queue, transfer)
            for _ in 0..<200 {
                if await queue.tasks().first?.status == .failed { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let record = await queue.tasks().first
            XCTAssertEqual(record?.status, .failed)
            XCTAssertEqual(record?.errorMessage?.contains("重新解析"), false, record?.errorMessage ?? "")
            isFull.unlock()
            await queue.retry(taskID: "bg-launch-task")
        })
    }

    private func exerciseRelaunchAfterBackgroundFinish(
        finish: BackgroundFinishPlan?, saves: Bool, clip: TimeRangeSeconds? = nil,
        inlineLimit: Int64 = LiveDownloadQueue.maxInlineBackgroundFinishBytes,
        lastPartIsLate: Bool = false,
        lastPartURLs: [URL] = [],
        lastPartCount: Int = 1,
        headers: [String: String] = [:],
        session: URLSessionConfiguration? = nil,
        freeSpace: @escaping LiveDownloadQueue.AvailableDiskSpaceProvider = { _ in nil },
        onImport: @escaping @Sendable () async -> Void = {},
        onMerge: @escaping @Sendable () async -> Void = {},
        onLoadPreferences: @escaping @Sendable () async -> Void = {},
        launch: (LiveDownloadQueue, LiveBackgroundTransfer) async throws -> Void = { queue, _ in await queue.recoverAfterLaunch() }
    ) async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-P0-41-Launch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        relaunchGuard = netGuard
        let prefsStore = HookedPreferences(onLoad: onLoadPreferences)
        let mediaSaver = NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend())
        let library = FakeLibrary()
        let notifier = RecordingNotifier()

        let taskID = "bg-launch-task"
        let workDir = paths.workDirectory(forTaskID: taskID)
        let bgDir = paths.backgroundChunksDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: bgDir, withIntermediateDirectories: true)

        let totalSize = 32_000
        let fullPayload = Data((0..<totalSize).map { UInt8(($0 * 17 + 3) & 0xFF) })
        let partURL = workDir.appendingPathComponent("video.mp4.part", isDirectory: false)
        let stateURL = workDir.appendingPathComponent("video.mp4.part.vdstate", isDirectory: false)
        let chunkURL = bgDir.appendingPathComponent("chunk_1_0_16000_32000.bin", isDirectory: false)

        var partial = Data(count: totalSize)
        partial.replaceSubrange(0..<16_000, with: fullPayload.subdata(in: 0..<16_000))
        try partial.write(to: partURL)
        try fullPayload.subdata(in: 16_000..<totalSize).write(to: chunkURL)
        try VDStateFile.write(
            VDStateFile.Snapshot(
                total: Int64(totalSize),
                segments: [VDStateFile.Segment(start: 0, end: Int64(totalSize), done: 16_000)]
            ),
            to: stateURL
        )

        try await store.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "重启后自动收尾任务",
            platform: "B站",
            optionLabel: "1080P",
            status: .paused,
            flags: DownloadFlags(subtitles: true, cover: true),
            mediaKey: "BiliBili:BVLaunch",
            sourceURL: "https://www.bilibili.com/video/BVLaunch",
            optionIndex: 0,
            savedTag: "1080P",
            clipRange: clip,
            workDirectory: workDir.path,
            totalBytes: Int64(totalSize)
        ))
        let partSize = 16_000 / lastPartCount
        let state: BackgroundChunkState = !lastPartURLs.isEmpty ? .pending : lastPartIsLate ? .downloading : .completed
        var parts: [BackgroundChunkRecord] = []
        for start in stride(from: 16_000, to: totalSize, by: partSize) {
            parts.append(BackgroundChunkRecord(
                id: 0,
                taskID: taskID,
                streamIndex: 0,
                partFilePath: partURL.path,
                startOffset: Int64(start),
                endOffset: Int64(start + partSize),
                state: state,
                localFilePath: state == .completed ? chunkURL.path : nil
            ))
        }
        try await store.insertChunks(parts)
        deliverLastPart = {
            for chunk in try await store.fetchChunks(taskID: taskID, states: nil) {
                try await store.markChunkCompleted(chunkID: chunk.id, localFilePath: chunkURL.path)
            }
        }
        partFile = partURL
        defer { (deliverLastPart, partFile, makeApp, relaunched, relaunchGuard) = (nil, nil, nil, nil, nil) }

        try Data("audio".utf8).write(to: workDir.appendingPathComponent("audio.m4a"))
        try saveTestPlan(id: taskID, part: partURL, total: Int64(totalSize), pre: 16_000, finish: finish,
                         urls: lastPartURLs.map(\.absoluteString), headers: headers, paths: paths)
        let runtime = Tier2EndToEndMockRuntime(
            fullPayload: fullPayload,
            initialDownloadedBytes: 16_000,
            streamURL: URL(string: "https://cdn.example.test/unused.mp4")!,
            maxChunkBytes: 16_000,
            onImport: onImport
        )

        let newApp = {
            let transfer = LiveBackgroundTransfer(
                store: store,
                pythonRuntime: runtime,
                progressStore: progressStore,
                netGuard: netGuard,
                notifier: notifier,
                paths: paths,
                sessionConfiguration: session ?? Self.mockSession(),
                maxConcurrentTasks: 4 // so that parts are left to ask for later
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
                postProcessor: MediaPostProcessor(merge: { video, audio, output, _ in
                    XCTAssertEqual([video.lastPathComponent, audio.lastPathComponent], ["video.mp4", "audio.m4a"])
                    await onMerge()
                    try (Data(contentsOf: video) + Data(contentsOf: audio)).write(to: output)
                    return output
                }, exportLocal: { _, target, range, _ in
                    XCTAssertEqual(range, clip)
                    try Data("clip".utf8).write(to: target)
                    return .init(range: range, duration: range?.duration ?? 0, video: true, audio: true)
                }, verifyExport: { _, _ in }),
                notifier: notifier,
                availableDiskSpace: freeSpace,
                maxInlineBackgroundFinishBytes: inlineLimit
            )
            return (queue, transfer)
        }
        makeApp = newApp
        let (firstQueue, transfer) = newApp()

        try await launch(firstQueue, transfer)
        let queue = relaunched ?? firstQueue

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            if await queue.tasks().first(where: { $0.id == taskID })?.status == (saves ? .done : .failed) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let finalTasks = await queue.tasks()
        let finalRecord = try XCTUnwrap(finalTasks.first(where: { $0.id == taskID }))
        if saves {
            XCTAssertEqual(finalRecord.status, .done, finalRecord.errorMessage ?? "")
            let saved = try XCTUnwrap(finalRecord.savedURI.flatMap(URL.init(string:)))
            let expected = clip != nil ? Data("clip".utf8) : finish?.files.count == 2 ? fullPayload + Data("audio".utf8) : fullPayload
            XCTAssertEqual(try Data(contentsOf: saved), expected)
            XCTAssertEqual(finalRecord.note, "App 关闭后在后台下完，没有保存下载记录、字幕、封面和简介")
            let calls = await runtime.downloadCalls
            XCTAssertEqual(calls, 0)
            var stored = try await store.fetchAllTasks().first
            while stored?.status != .done, Date() < deadline { // saved just after the queue shows it
                try await Task.sleep(for: .milliseconds(10))
                stored = try await store.fetchAllTasks().first
            }
            XCTAssertEqual(stored?.status, .done)
            XCTAssertEqual(stored?.savedURI, finalRecord.savedURI)
            return
        }
        XCTAssertEqual(finalRecord.status, .failed)
        XCTAssertTrue(finalRecord.errorMessage?.contains("重新解析") == true)
        XCTAssertNil(finalRecord.savedURI)
        let downloadCalls = await runtime.downloadCalls
        XCTAssertEqual(downloadCalls, 0)
        XCTAssertEqual(try Data(contentsOf: workDir.appendingPathComponent("video.mp4")), fullPayload)
        let chunks = try await store.fetchChunks(taskID: taskID, states: nil)
        XCTAssertEqual(chunks.map(\.state), [.reconciled])
        let completedIDs = await notifier.completedTaskIDs
        XCTAssertTrue(completedIDs.isEmpty)
        let history = await library.recentDownloads(limit: 10)
        XCTAssertTrue(history.isEmpty)
    }

    func testBoundedFourSlotSlidingWindowStreamsToPartAndMatchesSHA256() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-SlidingWindow-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = RecordingNotifier()

        let taskID = "bg-sliding-window-20"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let chunkSize = 64_000
        let preDownloaded = 128_000
        let remainingSlices = 20
        let totalSize = preDownloaded + remainingSlices * chunkSize
        let originalBytes = Self.deterministicBytes(count: totalSize, seed: 0xCAFE_BEEF_0020)
        let expectedSHA256 = Self.sha256Hex(of: originalBytes)

        let partURL = workDir.appendingPathComponent("big.mp4.part", isDirectory: false)
        let stateURL = workDir.appendingPathComponent("big.mp4.part.vdstate", isDirectory: false)
        var partialData = Data(count: totalSize)
        partialData.replaceSubrange(0..<preDownloaded, with: originalBytes.subdata(in: 0..<preDownloaded))
        try partialData.write(to: partURL)
        try VDStateFile.write(
            VDStateFile.Snapshot(
                total: Int64(totalSize),
                segments: [VDStateFile.Segment(start: 0, end: Int64(totalSize), done: Int64(preDownloaded))]
            ),
            to: stateURL
        )

        try await store.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "20 切片有界滑窗压测",
            platform: "B站",
            optionLabel: "4K",
            status: .running,
            workDirectory: workDir.path,
            totalBytes: Int64(totalSize)
        ))

        let mockURL = URL(string: "https://cdn.example.test/sliding-window-\(UUID().uuidString).mp4")!
        RangeMockURLProtocol.register(url: mockURL, data: originalBytes, delayMs: 20)
        defer { RangeMockURLProtocol.unregister(url: mockURL) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [RangeMockURLProtocol.self]

        let runtime = HandoffMockPythonRuntime(
            taskID: taskID,
            partURL: partURL,
            stateURL: stateURL,
            streamURL: mockURL,
            maxChunkBytes: Int64(chunkSize)
        )
        let transfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: runtime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            paths: paths,
            sessionConfiguration: sessionConfig,
            maxConcurrentTasks: 4
        )

        let ranges = try await transfer.prepareHandoff(taskID: taskID)
        XCTAssertEqual(ranges.count, remainingSlices)

        let deadline = Date().addingTimeInterval(15.0)
        var completedRows: [BackgroundChunkRecord] = []
        while Date() < deadline {
            completedRows = try await store.fetchChunks(taskID: taskID, states: [.completed])
            if completedRows.count == remainingSlices && completedRows.allSatisfy({ $0.localFilePath == nil }) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(completedRows.count, remainingSlices)
        XCTAssertTrue(completedRows.allSatisfy { $0.localFilePath == nil })

        let metrics = RangeMockURLProtocol.metrics(for: mockURL)
        XCTAssertEqual(metrics.totalRequests, remainingSlices)
        XCTAssertLessThanOrEqual(metrics.peakInFlight, 4)
        XCTAssertGreaterThanOrEqual(metrics.peakInFlight, 2, "Sliding window should utilize concurrent slots up to 4")

        let bgDir = paths.backgroundChunksDirectory(forTaskID: taskID)
        let leftoverBins = ((try? FileManager.default.contentsOfDirectory(at: bgDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "bin" }
        XCTAssertTrue(leftoverBins.isEmpty, "Every chunk .bin must disappear immediately after flush")

        let reconciled = try await transfer.reconcilePendingChunks(forTaskID: taskID)
        XCTAssertEqual(reconciled, remainingSlices)
        XCTAssertEqual(Self.sha256Hex(of: try Data(contentsOf: partURL)), expectedSHA256)
        XCTAssertTrue(try VDStateFile.read(at: stateURL).isComplete)
    }

    func testLargeStreamHandoffUsesTwoSQLiteTransactionsAndGivesTheSystemAllParts() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-LargeTx-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let backingStore = try GRDBDownloadStore(paths: paths)
        let countingStore = CountingDownloadStore(wrapping: backingStore)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = RecordingNotifier()

        let taskID = "bg-276gb-tx-check"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let totalSize: Int64 = 2_963_527_434 // 2.76 GiB
        let partURL = workDir.appendingPathComponent("huge.mp4.part", isDirectory: false)
        let stateURL = workDir.appendingPathComponent("huge.mp4.part.vdstate", isDirectory: false)
        try VDStateFile.write(
            VDStateFile.Snapshot(
                total: totalSize,
                segments: [VDStateFile.Segment(start: 0, end: totalSize, done: 0)]
            ),
            to: stateURL
        )

        try await backingStore.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "2.76 GB 事务数验证",
            platform: "B站",
            optionLabel: "4K",
            status: .running,
            workDirectory: workDir.path,
            totalBytes: totalSize
        ))

        let mockURL = URL(string: "https://cdn.example.test/huge-\(UUID().uuidString).mp4")!
        RangeMockURLProtocol.register(url: mockURL, data: Data(count: 1024), holdFromRequestIndex: 0)
        defer { RangeMockURLProtocol.unregister(url: mockURL) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [RangeMockURLProtocol.self]

        let runtime = HandoffMockPythonRuntime(
            taskID: taskID,
            partURL: partURL,
            stateURL: stateURL,
            streamURL: mockURL,
            maxChunkBytes: 0
        )
        let transfer = LiveBackgroundTransfer(
            store: countingStore,
            pythonRuntime: runtime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            paths: paths,
            sessionConfiguration: sessionConfig
        )
        transfer.availableDiskSpace = { _ in 8 << 30 }

        let ranges = try await transfer.prepareHandoff(taskID: taskID)
        XCTAssertEqual(ranges.count, 80)

        let counts = await countingStore.counts()
        XCTAssertEqual(counts.replaceChunks, 1, "Single atomic replaceChunks transaction expected")
        XCTAssertEqual(counts.insertChunks, 0, "Should not use non-atomic insertChunks")
        XCTAssertEqual(counts.markChunksDownloading, 1, "Single batched markChunksDownloading transaction expected")
        XCTAssertEqual(counts.markChunkDownloading, 0, "Should not issue per-chunk markChunkDownloading transactions")

        let downloadingRows = try await backingStore.fetchChunks(taskID: taskID, states: [.downloading])
        let pendingRows = try await backingStore.fetchChunks(taskID: taskID, states: [.pending])
        XCTAssertEqual(downloadingRows.count, 80)
        XCTAssertEqual(pendingRows.count, 0)

        // With little room only what fits is asked for, but never fewer than four parts.
        for (free, expected) in [(Int64(1 << 30), 14), (100 << 20, 4)] {
            transfer.availableDiskSpace = { _ in free }
            _ = try await transfer.prepareHandoff(taskID: taskID)
            let asked = try await backingStore.fetchChunks(taskID: taskID, states: [.downloading])
            XCTAssertEqual(asked.count, expected)
        }

        let reclaimed = await transfer.cancelAndReclaim(taskID: taskID, flushCompleted: false)
        XCTAssertTrue(reclaimed)
        let afterRows = try await backingStore.fetchChunks(taskID: taskID, states: nil)
        XCTAssertTrue(afterRows.isEmpty)
    }

    func testColdWakePumpsPendingChunksFromHandoffPlanWithoutMemoryCache() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-ColdWake-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = RecordingNotifier()

        let taskID = "bg-cold-wake-task"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let chunkSize = 64_000
        let totalChunks = 10
        let totalSize = chunkSize * totalChunks
        let originalBytes = Self.deterministicBytes(count: totalSize, seed: 0xC01D_A4AE_0010)
        let expectedSHA256 = Self.sha256Hex(of: originalBytes)

        let partURL = workDir.appendingPathComponent("cold.mp4.part", isDirectory: false)
        let stateURL = workDir.appendingPathComponent("cold.mp4.part.vdstate", isDirectory: false)
        try Data(count: totalSize).write(to: partURL)
        try VDStateFile.write(
            VDStateFile.Snapshot(
                total: Int64(totalSize),
                segments: [VDStateFile.Segment(start: 0, end: Int64(totalSize), done: 0)]
            ),
            to: stateURL
        )

        try await store.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "冷唤醒续派测试",
            platform: "B站",
            optionLabel: "1080P",
            status: .running,
            workDirectory: workDir.path,
            totalBytes: Int64(totalSize)
        ))

        let mockURL = URL(string: "https://cdn.example.test/coldwake-\(UUID().uuidString).mp4")!
        let customHeaders = [
            "Referer": "https://www.bilibili.com/video/BV1ColdWake",
            "X-Wake-Token": "persisted-header-token"
        ]
        RangeMockURLProtocol.register(url: mockURL, data: originalBytes, holdFromRequestIndex: 0)
        defer { RangeMockURLProtocol.unregister(url: mockURL) }

        let runtime = HandoffMockPythonRuntime(
            taskID: taskID,
            partURL: partURL,
            stateURL: stateURL,
            streamURL: mockURL,
            maxChunkBytes: Int64(chunkSize),
            headers: customHeaders
        )

        // Process 1: prepare handoff (persists `handoff_plan.json` and 4 downloading + 6 pending chunks), then terminate.
        do {
            let config1 = URLSessionConfiguration.ephemeral
            config1.protocolClasses = [RangeMockURLProtocol.self]
            let transfer1 = LiveBackgroundTransfer(
                store: store,
                pythonRuntime: runtime,
                progressStore: progressStore,
                netGuard: netGuard,
                notifier: notifier,
                paths: paths,
                sessionConfiguration: config1,
            maxConcurrentTasks: 4
            )
            let scheduled = try await transfer1.prepareHandoff(taskID: taskID)
            XCTAssertEqual(scheduled.count, totalChunks)
        }

        let planPath = BackgroundHandoffPlanStore.planURL(paths: paths, taskID: taskID).path
        XCTAssertTrue(FileManager.default.fileExists(atPath: planPath))

        let initialDownloading = try await store.fetchChunks(taskID: taskID, states: [.downloading])
        let initialPending = try await store.fetchChunks(taskID: taskID, states: [.pending])
        XCTAssertEqual(initialDownloading.count, 4)
        XCTAssertEqual(initialPending.count, 6)

        // Simulate the first 4 chunks having finished & flushed before cold wake pumps the remaining 6.
        let writer = BackgroundChunkStreamWriter()
        let bgDir = paths.backgroundChunksDirectory(forTaskID: taskID)
        for chunk in initialDownloading {
            let tmpBin = bgDir.appendingPathComponent("simulated_\(chunk.id).bin", isDirectory: false)
            let slice = originalBytes.subdata(in: Int(chunk.startOffset)..<Int(chunk.endOffset))
            try slice.write(to: tmpBin)
            try await writer.writeChunkAndDeleteTemp(
                localFileURL: tmpBin,
                toPartPath: chunk.partFilePath,
                startOffset: chunk.startOffset,
                endOffset: chunk.endOffset
            )
            try await store.markChunkFlushedToPart(chunkID: chunk.id)
        }

        // Re-register mock server cleanly (no hold) to serve remaining 6 chunks to brand-new Process 2 instance.
        RangeMockURLProtocol.register(url: mockURL, data: originalBytes, delayMs: 10)

        let config2 = URLSessionConfiguration.ephemeral
        config2.protocolClasses = [RangeMockURLProtocol.self]
        let transfer2 = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: runtime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            paths: paths,
            sessionConfiguration: config2,
            maxConcurrentTasks: 4
        )

        // Process 2 has ZERO in-memory cache; pumping must recover URL candidates & headers from `handoff_plan.json`.
        let pumped = try await transfer2.pumpPendingChunks(forTaskID: taskID)
        XCTAssertEqual(pumped, 4)

        let deadline = Date().addingTimeInterval(10.0)
        var completedRows: [BackgroundChunkRecord] = []
        while Date() < deadline {
            completedRows = try await store.fetchChunks(taskID: taskID, states: [.completed])
            if completedRows.count == totalChunks && completedRows.allSatisfy({ $0.localFilePath == nil }) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(completedRows.count, totalChunks)

        let metrics = RangeMockURLProtocol.metrics(for: mockURL)
        XCTAssertEqual(metrics.totalRequests, 6)
        XCTAssertLessThanOrEqual(metrics.peakInFlight, 4)
        XCTAssertEqual(metrics.capturedHeaders.count, 6)
        for headers in metrics.capturedHeaders {
            XCTAssertEqual(headers["Referer"], customHeaders["Referer"])
            XCTAssertEqual(headers["X-Wake-Token"], customHeaders["X-Wake-Token"])
        }

        let reconciled = try await transfer2.reconcilePendingChunks(forTaskID: taskID)
        XCTAssertEqual(reconciled, totalChunks)
        XCTAssertEqual(Self.sha256Hex(of: try Data(contentsOf: partURL)), expectedSHA256)
        XCTAssertTrue(try VDStateFile.read(at: stateURL).isComplete)
    }

    func testCancelAndReclaimAndReclaimAllToForegroundRoundTrip() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Reclaim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = RecordingNotifier()

        let taskID = "bg-reclaim-roundtrip"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let chunkSize = 64_000
        let totalChunks = 10
        let totalSize = chunkSize * totalChunks
        let originalBytes = Self.deterministicBytes(count: totalSize, seed: 0xABCD_EF01_2345)
        let expectedSHA256 = Self.sha256Hex(of: originalBytes)

        let partURL = workDir.appendingPathComponent("reclaim.mp4.part", isDirectory: false)
        let stateURL = workDir.appendingPathComponent("reclaim.mp4.part.vdstate", isDirectory: false)
        try Data(count: totalSize).write(to: partURL)
        try VDStateFile.write(
            VDStateFile.Snapshot(
                total: Int64(totalSize),
                segments: [VDStateFile.Segment(start: 0, end: Int64(totalSize), done: 0)]
            ),
            to: stateURL
        )

        try await store.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "前后台交还往返测试",
            platform: "B站",
            optionLabel: "1080P",
            status: .running,
            workDirectory: workDir.path,
            totalBytes: Int64(totalSize)
        ))

        let mockURL = URL(string: "https://cdn.example.test/reclaim-\(UUID().uuidString).mp4")!
        // First 2 chunks complete immediately; chunks 3..6 are held in flight until cancelled by reclaim.
        RangeMockURLProtocol.register(url: mockURL, data: originalBytes, holdFromRequestIndex: 2)
        defer { RangeMockURLProtocol.unregister(url: mockURL) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [RangeMockURLProtocol.self]

        let runtime = HandoffMockPythonRuntime(
            taskID: taskID,
            partURL: partURL,
            stateURL: stateURL,
            streamURL: mockURL,
            maxChunkBytes: Int64(chunkSize)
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

        let firstRanges = try await transfer.prepareHandoff(taskID: taskID)
        XCTAssertEqual(firstRanges.count, totalChunks)

        // Wait until the first 2 chunks are flushed to `.part` and at least 1 subsequent request is held in flight.
        let waitDeadline = Date().addingTimeInterval(10.0)
        while Date() < waitDeadline {
            let done = try await store.fetchChunks(taskID: taskID, states: [.completed])
            let metrics = RangeMockURLProtocol.metrics(for: mockURL)
            if done.count == 2 && done.allSatisfy({ $0.localFilePath == nil }) && metrics.currentInFlight >= 1 {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        // Reclaim all to foreground: cancels held tasks, flushes 2 completed chunks to `.vdstate`, clears `bg_chunks` & plan.
        let reclaimedIDs = await transfer.reclaimAllToForeground()
        XCTAssertEqual(reclaimedIDs, [taskID])

        // Wait briefly for URLSession to deliver stopLoading on cancelled held tasks.
        let cancelDeadline = Date().addingTimeInterval(3.0)
        while Date() < cancelDeadline {
            if RangeMockURLProtocol.metrics(for: mockURL).currentInFlight == 0 {
                break
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let afterReclaimMetrics = RangeMockURLProtocol.metrics(for: mockURL)
        XCTAssertEqual(afterReclaimMetrics.currentInFlight, 0, "All in-flight URLSession tasks must be cancelled")
        XCTAssertGreaterThanOrEqual(afterReclaimMetrics.cancelledRequests, 1)

        // Completed 2 chunks must be preserved in `.part.vdstate` (8 * 64_000 bytes remaining).
        let midState = try VDStateFile.read(at: stateURL)
        let remainingBytes = midState.segments.reduce(Int64(0)) { $0 + $1.remainingLength }
        XCTAssertEqual(remainingBytes, Int64(8 * chunkSize))

        // `bg_chunks`, `handoff_plan.json`, and `work/<id>/bg/` must be clean.
        let remainingChunkRows = try await store.fetchChunks(taskID: taskID, states: nil)
        XCTAssertTrue(remainingChunkRows.isEmpty)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: BackgroundHandoffPlanStore.planURL(paths: paths, taskID: taskID).path)
        )
        let bgDir = paths.backgroundChunksDirectory(forTaskID: taskID)
        let residualFiles = (try? FileManager.default.contentsOfDirectory(at: bgDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(residualFiles.isEmpty)

        // Unknown task reclaim returns false cleanly.
        let unknownReclaimed = await transfer.cancelAndReclaim(taskID: "no-such-task", flushCompleted: true)
        XCTAssertFalse(unknownReclaimed)

        // Round-trip #2: re-handoff schedules ONLY the 8 remaining chunks with zero duplicate/orphan rows.
        RangeMockURLProtocol.register(url: mockURL, data: originalBytes, delayMs: 5)
        let secondRanges = try await transfer.prepareHandoff(taskID: taskID)
        XCTAssertEqual(secondRanges.count, 8)

        let secondDeadline = Date().addingTimeInterval(10.0)
        while Date() < secondDeadline {
            let done = try await store.fetchChunks(taskID: taskID, states: [.completed])
            if done.count == 8 && done.allSatisfy({ $0.localFilePath == nil }) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let reconciled = try await transfer.reconcilePendingChunks(forTaskID: taskID)
        XCTAssertEqual(reconciled, 8)
        XCTAssertEqual(Self.sha256Hex(of: try Data(contentsOf: partURL)), expectedSHA256)
        XCTAssertTrue(try VDStateFile.read(at: stateURL).isComplete)
    }

    func testHandleAppDidEnterBackgroundStopsEarlyWhenExpired() async throws {
        let store = try GRDBDownloadStore.inMemory()
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = RecordingNotifier()
        let runtime = UnsupportedHandoffRuntime()

        let transfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: runtime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier
        )

        // Case 1: Already expired before entering loop -> zero tasks processed, zero notifications.
        let immediatePaused = ActorBox<[String]>([])
        await transfer.handleAppDidEnterBackground(
            activeTaskIDs: ["task-a", "task-b"],
            isExpired: { true }
        ) { id in
            await immediatePaused.mutate { $0.append(id) }
        }
        let immediatePausedIDs = await immediatePaused.value
        XCTAssertEqual(immediatePausedIDs, [])
        let initialNotifCount = await notifier.backgroundPausedCount
        XCTAssertEqual(initialNotifCount, 0)

        // Case 2: time runs out after the first task, while the second one is still being asked.
        final class AtomicBool: @unchecked Sendable {
            private let lock = NSLock()
            private var flag = false
            var value: Bool {
                lock.lock()
                defer { lock.unlock() }
                return flag
            }
            func set(_ next: Bool) {
                lock.lock()
                flag = next
                lock.unlock()
            }
        }
        let expiredFlag = AtomicBool()
        let partialPaused = ActorBox<[String]>([])
        let release = AsyncStream<Void>.makeStream()
        await runtime.holdExport(of: "task-2", until: release.stream)
        await transfer.handleAppDidEnterBackground(
            activeTaskIDs: ["task-1", "task-2"],
            isExpired: { expiredFlag.value }
        ) { id in
            await partialPaused.mutate { $0.append(id) }
            expiredFlag.set(true)
            release.continuation.finish()
        }
        let partialPausedIDs = await partialPaused.value
        XCTAssertEqual(partialPausedIDs, ["task-1"])
        let afterNotifCount = await notifier.backgroundPausedCount
        XCTAssertEqual(afterNotifCount, 0, "Expired background cycle should skip post-loop notification")
    }

    func testDynamicBundleIdentifierDerivation() {
        let expectedBase: String = {
            let trimmed = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "io.github.klaragraff.linkdownloader" : trimmed
        }()
        XCTAssertEqual(LiveBackgroundTransfer.defaultSessionIdentifier, "\(expectedBase).bgtransfer")
        XCTAssertEqual(LiveBackgroundTransfer.defaultContinuedIdentifierPrefix, "\(expectedBase).download")

        XCTAssertEqual(
            LiveBackgroundTransfer.makeSessionIdentifier(bundleIdentifier: "com.example.custom.app"),
            "com.example.custom.app.bgtransfer"
        )
        XCTAssertEqual(
            LiveBackgroundTransfer.makeContinuedIdentifierPrefix(bundleIdentifier: "com.example.custom.app"),
            "com.example.custom.app.download"
        )
        XCTAssertEqual(
            LiveBackgroundTransfer.makeSessionIdentifier(bundleIdentifier: nil),
            "io.github.klaragraff.linkdownloader.bgtransfer"
        )
        XCTAssertEqual(
            LiveBackgroundTransfer.makeContinuedIdentifierPrefix(bundleIdentifier: "   "),
            "io.github.klaragraff.linkdownloader.download"
        )
    }

    func testBackgroundRequestBlocksCellularUnderAskWhileAllowingExpensiveAndConstrainedWiFi() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-BG-CellularPolicy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let taskID = "bg-wifi-policy-1"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let payload = Self.deterministicBytes(count: 64 * 1024, seed: 42)
        let url = URL(string: "https://bg-policy-test.local/\(UUID().uuidString)/stream.m4s")!
        RangeMockURLProtocol.register(url: url, data: payload)
        defer { RangeMockURLProtocol.unregister(url: url) }

        let partURL = workDir.appendingPathComponent("video.m4s.part")
        let stateURL = workDir.appendingPathComponent("video.m4s.part.vdstate")
        FileManager.default.createFile(atPath: partURL.path, contents: Data(count: payload.count))
        try VDStateFile.write(
            VDStateFile.Snapshot(
                total: Int64(payload.count),
                segments: [VDStateFile.Segment(start: 0, end: Int64(payload.count), done: 0)]
            ),
            to: stateURL
        )
        try await store.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "蜂窝策略测试",
            platform: "B站",
            optionLabel: "1080P",
            status: .running,
            workDirectory: workDir.path,
            totalBytes: Int64(payload.count)
        ))

        let runtime = HandoffMockPythonRuntime(
            taskID: taskID,
            partURL: partURL,
            stateURL: stateURL,
            streamURL: url,
            maxChunkBytes: 0
        )
        let netGuard = LiveNetGuard(policy: .ask, initialState: .wifi, startMonitor: false)
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [RangeMockURLProtocol.self]

        let transfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: runtime,
            progressStore: LiveProgressStore(),
            netGuard: netGuard,
            notifier: NoopNotifier(),
            paths: paths,
            sessionConfiguration: sessionConfig
        )

        let ranges = try await transfer.prepareHandoff(taskID: taskID)
        XCTAssertEqual(ranges.count, 1)

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if RangeMockURLProtocol.metrics(for: url).totalRequests >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let metrics = RangeMockURLProtocol.metrics(for: url)
        XCTAssertEqual(metrics.totalRequests, 1)
        XCTAssertEqual(metrics.capturedAllowsCellular, [false], "Under .ask without cellular consent, background URLRequest must forbid cellular")
        XCTAssertEqual(metrics.capturedAllowsExpensive, [true], "Hotspot/expensive Wi-Fi must remain allowed")
        XCTAssertEqual(metrics.capturedAllowsConstrained, [true], "Low Data Mode Wi-Fi must remain allowed")
    }

    private static func deterministicBytes(count: Int, seed: UInt64) -> Data {
        var bytes = Data(count: count)
        bytes.withUnsafeMutableBytes { rawBuffer in
            let ptr = rawBuffer.bindMemory(to: UInt8.self)
            var state = seed
            for i in 0..<count {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                ptr[i] = UInt8((state >> 56) & 0xFF)
            }
        }
        return bytes
    }

    private static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Test Support Doubles

private final class RangeMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct Entry {
        let data: Data
        let delayMs: Int
        let holdFromRequestIndex: Int?
        let error: URLError.Code?
        let sendsHalfFirst: Bool
    }

    struct Metrics: Sendable {
        var currentInFlight: Int = 0
        var peakInFlight: Int = 0
        var totalRequests: Int = 0
        var cancelledRequests: Int = 0
        var capturedHeaders: [[String: String]] = []
        var capturedAllowsCellular: [Bool] = []
        var capturedAllowsExpensive: [Bool] = []
        var capturedAllowsConstrained: [Bool] = []
    }

    private static let lock = NSLock()
    private static var entries: [URL: Entry] = [:]
    private static var metricsByURL: [URL: Metrics] = [:]
    private static let responseQueue = DispatchQueue(label: "RangeMockURLProtocol.response", attributes: .concurrent)

    private let instanceLock = NSLock()
    private var finished = false
    private var activeURL: URL?

    static func register(
        url: URL,
        data: Data,
        delayMs: Int = 0,
        holdFromRequestIndex: Int? = nil,
        error: URLError.Code? = nil,
        sendsHalfFirst: Bool = false
    ) {
        lock.lock()
        entries[url] = Entry(data: data, delayMs: delayMs, holdFromRequestIndex: holdFromRequestIndex, error: error,
                             sendsHalfFirst: sendsHalfFirst)
        metricsByURL[url] = Metrics()
        lock.unlock()
    }

    static func unregister(url: URL) {
        lock.lock()
        entries.removeValue(forKey: url)
        metricsByURL.removeValue(forKey: url)
        lock.unlock()
    }

    static func metrics(for url: URL) -> Metrics {
        lock.lock()
        defer { lock.unlock() }
        return metricsByURL[url] ?? Metrics()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        lock.lock()
        let exists = entries[url] != nil
        lock.unlock()
        return exists
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }

        Self.lock.lock()
        let entry = Self.entries[url]
        var m = Self.metricsByURL[url] ?? Metrics()
        let requestIndex = m.totalRequests
        m.totalRequests += 1
        m.currentInFlight += 1
        if m.currentInFlight > m.peakInFlight {
            m.peakInFlight = m.currentInFlight
        }
        m.capturedHeaders.append(request.allHTTPHeaderFields ?? [:])
        m.capturedAllowsCellular.append(request.allowsCellularAccess)
        m.capturedAllowsExpensive.append(request.allowsExpensiveNetworkAccess)
        m.capturedAllowsConstrained.append(request.allowsConstrainedNetworkAccess)
        Self.metricsByURL[url] = m
        Self.lock.unlock()

        instanceLock.lock()
        activeURL = url
        instanceLock.unlock()

        guard let entry else {
            markFinished(cancelled: false)
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        if let holdIndex = entry.holdFromRequestIndex, requestIndex >= holdIndex {
            // Keep request in flight until URLSession cancels it (`stopLoading()`).
            return
        }

        if entry.sendsHalfFirst, let range = request.value(forHTTPHeaderField: "Range")?.dropFirst(6).split(separator: "-"),
           let start = Int(range[0]), let last = Int(range[1]) {
            let middle = (start + last + 1) / 2
            client?.urlProtocol(self, didReceive: HTTPURLResponse(
                url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(last + 1 - start)", "Content-Range": "bytes \(start)-\(last)/\(entry.data.count)"]
            )!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: entry.data.subdata(in: start..<middle))
            Self.responseQueue.asyncAfter(deadline: .now() + .milliseconds(entry.delayMs)) { [weak self] in
                guard let self, self.markFinished(cancelled: false) else { return }
                self.client?.urlProtocol(self, didLoad: entry.data.subdata(in: middle..<(last + 1)))
                self.client?.urlProtocolDidFinishLoading(self)
            }
            return
        }

        let deliver: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            guard self.markFinished(cancelled: false) else { return }
            if let error = entry.error {
                self.client?.urlProtocol(self, didFailWithError: URLError(error))
                return
            }
            let fullData = entry.data
            if let rangeHeader = self.request.value(forHTTPHeaderField: "Range"),
               rangeHeader.hasPrefix("bytes=") {
                let parts = rangeHeader.dropFirst("bytes=".count).split(separator: "-")
                if parts.count == 2,
                   let start = Int(parts[0]),
                   let endInclusive = Int(parts[1]),
                   start >= 0, endInclusive < fullData.count, start <= endInclusive {
                    let slice = url.path == "/repeated" ? fullData.prefix(4) : fullData.subdata(in: start..<(endInclusive + 1))
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 206,
                        httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Length": "\(slice.count)",
                            "Content-Range": url.path == "/repeated" ? "bytes 0-3/8" : "bytes \(start)-\(endInclusive)/\(fullData.count)"
                        ]
                    )!
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocol(self, didLoad: slice)
                    self.client?.urlProtocolDidFinishLoading(self)
                    return
                }
            }

            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(fullData.count)"]
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: fullData)
            self.client?.urlProtocolDidFinishLoading(self)
        }

        if entry.delayMs > 0 {
            Self.responseQueue.asyncAfter(deadline: .now() + .milliseconds(entry.delayMs), execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        _ = markFinished(cancelled: true)
    }

    @discardableResult
    private func markFinished(cancelled: Bool) -> Bool {
        instanceLock.lock()
        if finished {
            instanceLock.unlock()
            return false
        }
        finished = true
        let url = activeURL
        instanceLock.unlock()

        if let url {
            Self.lock.lock()
            if var m = Self.metricsByURL[url] {
                m.currentInFlight = max(0, m.currentInFlight - 1)
                if cancelled {
                    m.cancelledRequests += 1
                }
                Self.metricsByURL[url] = m
            }
            Self.lock.unlock()
        }
        return true
    }
}

actor CountingDownloadStore: DownloadStore {
    var snapshots = 0
    var allReads = 0
    func recoverTaskSnapshot() async throws -> [DownloadTaskRecord] {
        snapshots += 1
        return try await base.recoverTaskSnapshot()
    }

    var runningGate: QueueTestGate?
    var readGate: QueueTestGate?
    func gateRunning(_ gate: QueueTestGate) { runningGate = gate }
    func gateRead(_ gate: QueueTestGate) { readGate = gate }

    struct Counts: Sendable {
        var replaceChunks: Int = 0
        var insertChunks: Int = 0
        var markChunksDownloading: Int = 0
        var markChunkDownloading: Int = 0
    }

    private let base: any DownloadStore
    private var recorded = Counts()

    init(wrapping base: any DownloadStore) {
        self.base = base
    }

    func counts() -> Counts { recorded }

    func fetchAllTasks() async throws -> [DownloadTaskRecord] {
        allReads += 1
        return try await base.fetchAllTasks()
    }
    func fetchTask(id: String) async throws -> DownloadTaskRecord? { try await base.fetchTask(id: id) }
    func upsertTask(_ record: DownloadTaskRecord) async throws {
        if record.status == .running { await runningGate?.holdFirst() }
        try await base.upsertTask(record)
    }
    func deleteTask(id: String) async throws { try await base.deleteTask(id: id) }
    func resetInterruptedTasksToPaused() async throws -> [DownloadTaskRecord] { try await base.resetInterruptedTasksToPaused() }

    func insertChunks(_ chunks: [BackgroundChunkRecord]) async throws {
        recorded.insertChunks += 1
        try await base.insertChunks(chunks)
    }

    func replaceChunks(taskID: String, with chunks: [BackgroundChunkRecord]) async throws -> [BackgroundChunkRecord] {
        recorded.replaceChunks += 1
        return try await base.replaceChunks(taskID: taskID, with: chunks)
    }

    func markChunkDownloading(chunkID: Int64, sessionTaskIdentifier: Int) async throws {
        recorded.markChunkDownloading += 1
        try await base.markChunkDownloading(chunkID: chunkID, sessionTaskIdentifier: sessionTaskIdentifier)
    }

    func markChunksDownloading(_ updates: [(chunkID: Int64, sessionTaskIdentifier: Int)]) async throws {
        recorded.markChunksDownloading += 1
        try await base.markChunksDownloading(updates)
    }

    func markChunkCompleted(chunkID: Int64, localFilePath: String) async throws {
        try await base.markChunkCompleted(chunkID: chunkID, localFilePath: localFilePath)
    }

    func markChunkFlushedToPart(chunkID: Int64) async throws {
        try await base.markChunkFlushedToPart(chunkID: chunkID)
    }

    func markChunkFailed(chunkID: Int64) async throws {
        try await base.markChunkFailed(chunkID: chunkID)
    }

    func fetchChunks(taskID: String, states: Set<BackgroundChunkState>?) async throws -> [BackgroundChunkRecord] {
        try await base.fetchChunks(taskID: taskID, states: states)
    }

    func fetchTaskIDsWithChunks(states: Set<BackgroundChunkState>) async throws -> [String] {
        await readGate?.holdFirst()
        return try await base.fetchTaskIDsWithChunks(states: states)
    }

    func markChunksReconciled(chunkIDs: [Int64]) async throws {
        try await base.markChunksReconciled(chunkIDs: chunkIDs)
    }

    func deleteChunks(taskID: String) async throws {
        try await base.deleteChunks(taskID: taskID)
    }
}

private actor HandoffMockPythonRuntime: PythonRuntime {
    let taskID: String
    let partURL: URL
    let stateURL: URL
    let streamURL: URL
    let maxChunkBytes: Int64
    let headers: [String: String]
    private(set) var cancelledTaskIDs: [String] = []
    private(set) var importedRangesCount: Int = 0

    init(
        taskID: String = "bg-sha256-task",
        partURL: URL,
        stateURL: URL,
        streamURL: URL,
        maxChunkBytes: Int64,
        headers: [String: String] = ["User-Agent": "CoreKitTest"]
    ) {
        self.taskID = taskID
        self.partURL = partURL
        self.stateURL = stateURL
        self.streamURL = streamURL
        self.maxChunkBytes = maxChunkBytes
        self.headers = headers
    }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func cancelTask(taskID: String) async {
        cancelledTaskIDs.append(taskID)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        switch function {
        case PythonBridgeFunction.handoffExport:
            let snapshot = try VDStateFile.read(at: stateURL)
            let remaining = snapshot.segments.compactMap { seg -> BackgroundChunkRange? in
                let start = seg.start + seg.done
                guard start < seg.end else { return nil }
                return BackgroundChunkRange(streamIndex: 0, startOffset: start, endOffset: seg.end)
            }
            let payload = HandoffExportPayload(
                taskID: taskID,
                supportsBackgroundHandoff: true,
                streams: [
                    HandoffStreamPlan(
                        streamIndex: 0,
                        urlCandidates: [streamURL.absoluteString],
                        headers: headers,
                        partFilePath: partURL.path,
                        stateFilePath: stateURL.path,
                        totalBytes: snapshot.total,
                        maxChunkBytes: maxChunkBytes,
                        remainingRanges: remaining
                    )
                ]
            )
            let data = try JSONEncoder().encode(payload)
            let inner = String(data: data, encoding: .utf8)!
            return "{\"ok\":true,\"data\":\(inner)}"

        case PythonBridgeFunction.handoffImport:
            let obj = try JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as! [String: Any]
            let rawRanges = (obj["done_ranges"] as? [[String: Any]]) ?? []
            let doneRanges = rawRanges.map { dict in
                HandoffDoneRange(
                    partFilePath: dict["part_file_path"] as! String,
                    startOffset: (dict["start_offset"] as! NSNumber).int64Value,
                    endOffset: (dict["end_offset"] as! NSNumber).int64Value
                )
            }
            importedRangesCount += doneRanges.count
            let state = try VDStateFile.subtractCompletedRanges(doneRanges, in: stateURL)
            let remaining = state.segments.reduce(Int64(0)) { $0 + $1.remainingLength }
            let final = LiveBackgroundTransfer.finalFilePath(forPartPath: partURL.path)
            return try BridgeJSONCodec.encodeObject(["ok": true, "data": [
                "updatedFiles": 1, "completedFiles": state.isComplete ? [final] : [], "remainingBytes": remaining
            ]])

        default:
            return "{\"ok\":true,\"data\":{}}"
        }
    }
}

private actor UnsupportedHandoffRuntime: PythonRuntime {
    private var held: (taskID: String, release: AsyncStream<Void>)?
    func holdExport(of taskID: String, until release: AsyncStream<Void>) { held = (taskID, release) }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 0, preloadDurationMs: 0, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        if function == PythonBridgeFunction.handoffExport {
            if let held, argsJSON.contains(held.taskID) { for await _ in held.release {} }
            return "{\"ok\":true,\"data\":{\"task_id\":\"hls-task-1\",\"supports_background_handoff\":false,\"reason\":\"HLS\",\"streams\":[]}}"
        }
        if function == PythonBridgeFunction.handoffImport {
            let args = try JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as! [String: Any]
            let ranges = args["done_ranges"] as! [[String: Any]]
            let paths = ranges.map { LiveBackgroundTransfer.finalFilePath(forPartPath: $0["part_file_path"] as! String) }
            return try BridgeJSONCodec.encodeObject(["ok": true, "data": [
                "updatedFiles": paths.count, "completedFiles": paths, "remainingBytes": 0
            ]])
        }
        return "{\"ok\":true,\"data\":{}}"
    }
}

actor RecordingNotifier: NotificationDelivering {
    private(set) var completedTaskIDs: [String] = []
    private(set) var failedTaskIDs: [String] = []
    private(set) var backgroundPausedCount: Int = 0
    private(set) var meteredPausedCalls: Int = 0

    func requestAuthorizationIfNeeded() async {}
    func notifyDownloadCompleted(taskID: String, title: String, tag: String, savedWhere: String) async {
        completedTaskIDs.append(taskID)
    }
    func notifyDownloadFailed(taskID: String, title: String, error: String) async {
        failedTaskIDs.append(taskID)
    }
    func notifyBackgroundPaused(pausedCount: Int) async {
        backgroundPausedCount += pausedCount
    }
    func notifyMeteredPaused(pausedCount: Int, remainingBytes: Int64) async {
        meteredPausedCalls += 1
    }
    func cancelMeteredNotification() async {}
}

actor ActorBox<T: Sendable> {
    var value: T
    init(_ value: T) { self.value = value }
    func mutate(_ block: (inout T) -> Void) { block(&value) }
}

private actor Tier2EndToEndMockRuntime: PythonRuntime {
    let fullPayload: Data
    let initialDownloadedBytes: Int
    let streamURL: URL
    let maxChunkBytes: Int64
    let onImport: @Sendable () async -> Void
    private(set) var downloadCalls: Int = 0
    private var cancelledIDs: Set<String> = []
    private var workDirByTask: [String: URL] = [:]

    init(
        fullPayload: Data,
        initialDownloadedBytes: Int,
        streamURL: URL,
        maxChunkBytes: Int64,
        onImport: @escaping @Sendable () async -> Void = {}
    ) {
        self.fullPayload = fullPayload
        self.initialDownloadedBytes = initialDownloadedBytes
        self.streamURL = streamURL
        self.maxChunkBytes = maxChunkBytes
        self.onImport = onImport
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
            workDirByTask[taskID] = workDir
            downloadCalls += 1

            let finalURL = workDir.appendingPathComponent("video.mp4", isDirectory: false)
            if FileManager.default.fileExists(atPath: finalURL.path) {
                let payload: [String: Any] = [
                    "ok": true,
                    "data": [
                        "files": [finalURL.path],
                        "subs": [],
                        "title": "后台交接自毁回归测试",
                        "tag": "1080P",
                        "index": 0,
                        "ext": "mp4"
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: payload)
                return String(data: data, encoding: .utf8)!
            }

            // Write initial partial `.part` + `.part.vdstate` and hold until cancelled for handoff.
            let partURL = workDir.appendingPathComponent("video.mp4.part", isDirectory: false)
            let stateURL = workDir.appendingPathComponent("video.mp4.part.vdstate", isDirectory: false)
            var partial = Data(count: fullPayload.count)
            partial.replaceSubrange(0..<initialDownloadedBytes, with: fullPayload.subdata(in: 0..<initialDownloadedBytes))
            try partial.write(to: partURL)
            try VDStateFile.write(
                VDStateFile.Snapshot(
                    total: Int64(fullPayload.count),
                    segments: [VDStateFile.Segment(start: 0, end: Int64(fullPayload.count), done: Int64(initialDownloadedBytes))]
                ),
                to: stateURL
            )

            for _ in 0..<250 {
                if cancelledIDs.contains(taskID) || Task.isCancelled {
                    cancelledIDs.remove(taskID)
                    return "{\"ok\":true,\"data\":{\"error\":\"已取消\",\"cancelled\":true}}"
                }
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
            return "{\"ok\":true,\"data\":{\"error\":\"timeout\"}}"

        case PythonBridgeFunction.handoffExport:
            let taskID = (args["task_id"] as? String) ?? ""
            guard let workDir = workDirByTask[taskID],
                  args["work_dir"] as? String == workDir.path,
                  args["key"] as? String == "BiliBili:BV41",
                  args["index"] as? Int == 0 else {
                return "{\"ok\":true,\"data\":{\"taskID\":\"\(taskID)\",\"supportsBackgroundHandoff\":false,\"streams\":[]}}"
            }
            let partURL = workDir.appendingPathComponent("video.mp4.part", isDirectory: false)
            let stateURL = workDir.appendingPathComponent("video.mp4.part.vdstate", isDirectory: false)
            let snapshot = try VDStateFile.read(at: stateURL)
            let remaining = snapshot.segments.compactMap { seg -> BackgroundChunkRange? in
                let start = seg.start + seg.done
                guard start < seg.end else { return nil }
                return BackgroundChunkRange(streamIndex: 0, startOffset: start, endOffset: seg.end)
            }
            let payload = HandoffExportPayload(
                taskID: taskID,
                supportsBackgroundHandoff: !remaining.isEmpty,
                streams: [
                    HandoffStreamPlan(
                        streamIndex: 0,
                        urlCandidates: [streamURL.absoluteString],
                        headers: ["User-Agent": "CoreKitTest"],
                        partFilePath: partURL.path,
                        stateFilePath: stateURL.path,
                        totalBytes: snapshot.total,
                        maxChunkBytes: maxChunkBytes,
                        remainingRanges: remaining
                    )
                ]
            )
            let data = try JSONEncoder().encode(payload)
            let inner = String(data: data, encoding: .utf8)!
            return "{\"ok\":true,\"data\":\(inner)}"

        case PythonBridgeFunction.handoffImport:
            let rawRanges = (args["done_ranges"] as? [[String: Any]]) ?? []
            var grouped: [String: [HandoffDoneRange]] = [:]
            for dict in rawRanges {
                let path = dict["part_file_path"] as! String
                let range = HandoffDoneRange(
                    partFilePath: path,
                    startOffset: (dict["start_offset"] as! NSNumber).int64Value,
                    endOffset: (dict["end_offset"] as! NSNumber).int64Value
                )
                grouped[path, default: []].append(range)
            }
            var completedFiles: [String] = []
            for (partPath, ranges) in grouped {
                let stateURL = URL(fileURLWithPath: partPath + ".vdstate")
                let snap = try VDStateFile.subtractCompletedRanges(ranges, in: stateURL)
                if snap.isComplete {
                    try? FileManager.default.removeItem(at: stateURL)
                    if partPath.hasSuffix(".part") {
                        let finalPath = String(partPath.dropLast(".part".count))
                        let finalURL = URL(fileURLWithPath: finalPath)
                        try? FileManager.default.removeItem(at: finalURL)
                        try FileManager.default.moveItem(at: URL(fileURLWithPath: partPath), to: finalURL)
                        completedFiles.append(finalPath)
                    }
                }
            }
            await onImport() // the file has its final name, the chunk rows do not say so yet
            let payload: [String: Any] = ["ok": true, "data": ["updatedFiles": grouped.count, "completedFiles": completedFiles, "remainingBytes": 0]]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return String(data: data, encoding: .utf8)!

        default:
            return "{\"ok\":true,\"data\":{}}"
        }
    }
}
