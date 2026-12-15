import CryptoKit
import XCTest
@testable import CoreKit

final class LiveBackgroundTransferTests: XCTestCase {
    func testRangeSlicingRespectsMaxChunkAndEightMegabyteCap() {
        let tenMB: Int64 = 10 * 1024 * 1024
        let eightMB: Int64 = 8 * 1024 * 1024
        let ranges = [BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: tenMB)]

        // Cap at 8 MB even if stream reports 10 MB `http_chunk_size`.
        let capped = LiveBackgroundTransfer.sliceRanges(ranges, maxChunkBytes: tenMB)
        XCTAssertEqual(capped.count, 2)
        XCTAssertEqual(capped[0], BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: eightMB))
        XCTAssertEqual(capped[1], BackgroundChunkRange(streamIndex: 0, startOffset: eightMB, endOffset: tenMB))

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

        // Wait for URLSessionDownloadDelegate to finish all 5 chunks and write them into `work/<id>/bg/` + `bg_chunks`.
        let deadline = Date().addingTimeInterval(10.0)
        var completedCount = 0
        while Date() < deadline {
            let completed = try await store.fetchChunks(taskID: taskID, states: [.completed])
            completedCount = completed.count
            if completedCount == 5 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(completedCount, 5, "All 5 background chunks should complete via URLSessionDownloadDelegate")

        // Verify chunk files were synchronously moved into `work/<id>/bg/`.
        let completedRecords = try await store.fetchChunks(taskID: taskID, states: [.completed])
        for rec in completedRecords {
            let localPath = try XCTUnwrap(rec.localFilePath)
            XCTAssertTrue(localPath.contains("/bg/"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: localPath))
        }

        // 6. Reconcile chunks back into `.part` and invoke `handoff_import`.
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

        // Verify GRDB `bg_chunks` are marked `.reconciled` and temp chunk files are cleaned up.
        let reconciledRows = try await store.fetchChunks(taskID: taskID, states: [.reconciled])
        XCTAssertEqual(reconciledRows.count, 5)
        for rec in completedRecords {
            if let path = rec.localFilePath {
                XCTAssertFalse(FileManager.default.fileExists(atPath: path))
            }
        }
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

    private static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Test Support Doubles

private final class RangeMockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var payloads: [URL: Data] = [:]

    static func register(url: URL, data: Data) {
        lock.lock()
        payloads[url] = data
        lock.unlock()
    }

    static func unregister(url: URL) {
        lock.lock()
        payloads.removeValue(forKey: url)
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        lock.lock()
        let exists = payloads[url] != nil
        lock.unlock()
        return exists
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock()
        let fullData = Self.payloads[url]
        Self.lock.unlock()
        guard let fullData else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        if let rangeHeader = request.value(forHTTPHeaderField: "Range"),
           rangeHeader.hasPrefix("bytes=") {
            let parts = rangeHeader.dropFirst("bytes=".count).split(separator: "-")
            if parts.count == 2,
               let start = Int(parts[0]),
               let endInclusive = Int(parts[1]),
               start >= 0, endInclusive < fullData.count, start <= endInclusive {
                let slice = fullData.subdata(in: start..<(endInclusive + 1))
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Length": "\(slice.count)",
                        "Content-Range": "bytes \(start)-\(endInclusive)/\(fullData.count)"
                    ]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: slice)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(fullData.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fullData)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor HandoffMockPythonRuntime: PythonRuntime {
    let partURL: URL
    let stateURL: URL
    let streamURL: URL
    let maxChunkBytes: Int64
    private(set) var cancelledTaskIDs: [String] = []
    private(set) var importedRangesCount: Int = 0

    init(partURL: URL, stateURL: URL, streamURL: URL, maxChunkBytes: Int64) {
        self.partURL = partURL
        self.stateURL = stateURL
        self.streamURL = streamURL
        self.maxChunkBytes = maxChunkBytes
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
                taskID: "bg-sha256-task",
                supportsBackgroundHandoff: true,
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
            try VDStateFile.subtractCompletedRanges(doneRanges, in: stateURL)
            return "{\"ok\":true,\"data\":{\"updated\":true}}"

        default:
            return "{\"ok\":true,\"data\":{}}"
        }
    }
}

private actor UnsupportedHandoffRuntime: PythonRuntime {
    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 0, preloadDurationMs: 0, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        if function == PythonBridgeFunction.handoffExport {
            return "{\"ok\":true,\"data\":{\"task_id\":\"hls-task-1\",\"supports_background_handoff\":false,\"reason\":\"HLS\",\"streams\":[]}}"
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
