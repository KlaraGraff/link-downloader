import CryptoKit
import Foundation
import XCTest
@testable import CoreKit

final class BackgroundWholeFileHandoffTests: XCTestCase {
    func testDualStreamRangedVideoAndWholeFileAudioCompleteInBackground() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-WholeFile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = NoopNotifier()

        let taskID = "bili-dual-stream-task"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // Video stream (streamIndex 0): 1,000,000 bytes, 10% already downloaded in .part + .part.vdstate.
        let videoTotal = 1_000_000
        let videoPreDownloaded = 100_000
        let videoBytes = Self.deterministicData(size: videoTotal, seed: 0x1111_2222_3333_4444)
        let videoFinalURL = workDir.appendingPathComponent("BV1test.80.m4s", isDirectory: false)
        let videoPartURL = workDir.appendingPathComponent("BV1test.80.m4s.part", isDirectory: false)
        let videoStateURL = workDir.appendingPathComponent("BV1test.80.m4s.part.vdstate", isDirectory: false)
        var videoPartial = Data(count: videoTotal)
        videoPartial.replaceSubrange(0..<videoPreDownloaded, with: videoBytes.subdata(in: 0..<videoPreDownloaded))
        try videoPartial.write(to: videoPartURL)
        try VDStateFile.write(
            VDStateFile.Snapshot(
                total: Int64(videoTotal),
                segments: [VDStateFile.Segment(start: 0, end: Int64(videoTotal), done: Int64(videoPreDownloaded))]
            ),
            to: videoStateURL
        )

        // Audio stream (streamIndex 1): unstarted, only filesize_approx (260_000) != actual (245_760).
        // Also leave a stale `.part` file on disk to verify cleanup when whole-file completes.
        let audioActualSize = 245_760
        let audioApproxSize = 260_000
        let audioBytes = Self.deterministicData(size: audioActualSize, seed: 0xAAAA_BBBB_CCCC_DDDD)
        let audioFinalURL = workDir.appendingPathComponent("BV1test.30280.m4s", isDirectory: false)
        let audioPartURL = workDir.appendingPathComponent("BV1test.30280.m4s.part", isDirectory: false)
        try Data("stale-partial".utf8).write(to: audioPartURL)

        try await store.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "B站双流后台交接测试",
            platform: "B站",
            optionLabel: "1080P",
            status: .running,
            workDirectory: workDir.path,
            totalBytes: Int64(videoTotal + audioApproxSize)
        ))

        let videoURL = URL(string: "https://upos-official.test/video.m4s")!
        let audioURL = URL(string: "https://upos-official.test/audio.m4s")!
        WholeFileMockURLProtocol.register(url: videoURL, handler: { request in
            guard let rangeHeader = request.value(forHTTPHeaderField: "Range"),
                  rangeHeader.hasPrefix("bytes=") else {
                return (400, Data("missing range".utf8))
            }
            let parts = rangeHeader.dropFirst("bytes=".count).split(separator: "-")
            let start = Int(parts[0]) ?? 0
            let end = Int(parts[1]) ?? (videoBytes.count - 1)
            return (206, videoBytes.subdata(in: start..<(end + 1)))
        })
        WholeFileMockURLProtocol.register(url: audioURL, handler: { request in
            // Whole-file stream MUST NOT send a Range header and MUST receive HTTP 200.
            if request.value(forHTTPHeaderField: "Range") != nil {
                return (416, Data("unexpected range header".utf8))
            }
            return (200, audioBytes)
        })
        defer {
            WholeFileMockURLProtocol.unregister(url: videoURL)
            WholeFileMockURLProtocol.unregister(url: audioURL)
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [WholeFileMockURLProtocol.self]

        let exportPayload: [String: Any] = [
            "taskID": taskID,
            "supportsBackgroundHandoff": true,
            "streams": [
                [
                    "streamIndex": 0,
                    "urlCandidates": [videoURL.absoluteString],
                    "headers": ["Accept-Encoding": "identity"],
                    "partFilePath": videoPartURL.path,
                    "stateFilePath": videoStateURL.path,
                    "finalFilePath": videoFinalURL.path,
                    "totalBytes": videoTotal,
                    "maxChunkBytes": 0,
                    "wholeFile": false,
                    "remainingRanges": [
                        ["streamIndex": 0, "startOffset": videoPreDownloaded, "endOffset": videoTotal]
                    ]
                ],
                [
                    "streamIndex": 1,
                    "urlCandidates": [audioURL.absoluteString],
                    "headers": ["Accept-Encoding": "identity"],
                    "partFilePath": audioPartURL.path,
                    "stateFilePath": audioPartURL.path + ".vdstate",
                    "finalFilePath": audioFinalURL.path,
                    "totalBytes": audioApproxSize,
                    "approximateSize": true,
                    "maxChunkBytes": 0,
                    "wholeFile": true,
                    "remainingRanges": [
                        ["streamIndex": 1, "startOffset": 0, "endOffset": -1]
                    ]
                ]
            ]
        ]
        let runtime = WholeFileStubPythonRuntime(exportPayload: exportPayload, videoStateURL: videoStateURL)

        let transfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: runtime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            paths: paths,
            sessionConfiguration: sessionConfig
        )

        let scheduled = try await transfer.prepareHandoff(taskID: taskID)
        XCTAssertEqual(scheduled.count, 2)
        XCTAssertEqual(scheduled[0], BackgroundChunkRange(streamIndex: 0, startOffset: Int64(videoPreDownloaded), endOffset: Int64(videoTotal)))
        XCTAssertTrue(scheduled[1].isWholeFile)
        XCTAssertEqual(scheduled[1], BackgroundChunkRange(streamIndex: 1, startOffset: 0, endOffset: -1))

        // Verify persisted handoff plan did NOT miscount undownloaded audio as pre-handoff bytes.
        let savedPlan = try XCTUnwrap(BackgroundHandoffPlanStore.load(taskID: taskID, paths: paths))
        XCTAssertEqual(savedPlan.preHandoffDownloadedBytes, Int64(videoPreDownloaded))

        // Wait for both ranged video chunk and whole-file audio chunk to complete and flush.
        let deadline = Date().addingTimeInterval(10.0)
        var completed: [BackgroundChunkRecord] = []
        while Date() < deadline {
            completed = try await store.fetchChunks(taskID: taskID, states: [.completed])
            if completed.count == 2 && completed.allSatisfy({ $0.localFilePath == nil }) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(completed.count, 2)

        // Verify request headers: video used Range, audio sent NO Range header.
        let videoRequests = WholeFileMockURLProtocol.recordedRequests(for: videoURL)
        XCTAssertEqual(videoRequests.count, 1)
        XCTAssertEqual(videoRequests[0].value(forHTTPHeaderField: "Range"), "bytes=100000-999999")

        let audioRequests = WholeFileMockURLProtocol.recordedRequests(for: audioURL)
        XCTAssertEqual(audioRequests.count, 1)
        XCTAssertNil(audioRequests[0].value(forHTTPHeaderField: "Range"), "Whole-file download must omit Range header")

        // Verify audio landed atomically at finalPath, stale .part was removed, and contents match SHA-256.
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioFinalURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioPartURL.path))
        XCTAssertEqual(Self.sha256Hex(of: try Data(contentsOf: audioFinalURL)), Self.sha256Hex(of: audioBytes))

        // Verify video .part matches original SHA-256 bit-for-bit and no `.bin` temp files remain.
        XCTAssertEqual(Self.sha256Hex(of: try Data(contentsOf: videoPartURL)), Self.sha256Hex(of: videoBytes))
        let bgDir = paths.backgroundChunksDirectory(forTaskID: taskID)
        let leftoverBins = ((try? FileManager.default.contentsOfDirectory(at: bgDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "bin" }
        XCTAssertTrue(leftoverBins.isEmpty)

        // Reconcile both streams via `handoff_import`.
        let reconciledCount = try await transfer.reconcilePendingChunks(forTaskID: taskID)
        XCTAssertEqual(reconciledCount, 2)

        let imports = await runtime.recordedImports
        XCTAssertEqual(imports.count, 1)
        let importCall = imports[0]
        let doneRanges = try XCTUnwrap(importCall["done_ranges"] as? [[String: Any]])
        XCTAssertEqual(doneRanges.count, 1)
        XCTAssertEqual(doneRanges[0]["part_file_path"] as? String, videoPartURL.path)
        let completedWhole = try XCTUnwrap(importCall["completed_whole_files"] as? [String])
        XCTAssertEqual(completedWhole, [audioFinalURL.path])

        // The queue can still verify the plan after reconciliation.
        let reconciledRows = try await store.fetchChunks(taskID: taskID, states: [.reconciled])
        XCTAssertEqual(reconciledRows.count, 2)
        XCTAssertTrue(try VDStateFile.read(at: videoStateURL).isComplete)
        XCTAssertTrue(FileManager.default.fileExists(atPath: BackgroundHandoffPlanStore.planURL(paths: paths, taskID: taskID).path))
    }

    func testWholeFileRejectsHtmlXmlAndHttp403ThenRetriesNextCandidateURL() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-WholeFileRetry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = NoopNotifier()

        let taskID = "whole-file-retry-task"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let audioFinalURL = workDir.appendingPathComponent("BV1retry.30280.m4s", isDirectory: false)
        let audioPartURL = workDir.appendingPathComponent("BV1retry.30280.m4s.part", isDirectory: false)
        let goodAudioBytes = Self.deterministicData(size: 131_072, seed: 0xDEAD_BEEF_CAFE_0001)

        try await store.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "整文件拦截页重试测试",
            platform: "B站",
            optionLabel: "音频",
            status: .running,
            workDirectory: workDir.path
        ))

        let url403 = URL(string: "https://cdn0.blocked.test/audio.m4s")!
        let urlHtml200 = URL(string: "https://cdn1.html.test/audio.m4s")!
        let urlXml200 = URL(string: "https://cdn2.xml.test/audio.m4s")!
        let urlGood = URL(string: "https://cdn3.good.test/audio.m4s")!

        WholeFileMockURLProtocol.register(url: url403) { _ in
            (403, Data("<html><body>403 Forbidden</body></html>".utf8))
        }
        WholeFileMockURLProtocol.register(url: urlHtml200) { _ in
            (200, Data("  \r\n<!DOCTYPE html><html><body>拦截页面</body></html>".utf8))
        }
        WholeFileMockURLProtocol.register(url: urlXml200) { _ in
            (200, Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>AccessDenied</Code></Error>".utf8))
        }
        WholeFileMockURLProtocol.register(url: urlGood) { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Range"))
            // Prior bad candidates must NOT have written anything to `audioFinalURL`.
            XCTAssertFalse(FileManager.default.fileExists(atPath: audioFinalURL.path))
            return (200, goodAudioBytes)
        }
        defer {
            for u in [url403, urlHtml200, urlXml200, urlGood] {
                WholeFileMockURLProtocol.unregister(url: u)
            }
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [WholeFileMockURLProtocol.self]

        let exportPayload: [String: Any] = [
            "taskID": taskID,
            "supportsBackgroundHandoff": true,
            "streams": [
                [
                    "streamIndex": 0,
                    "urlCandidates": [
                        url403.absoluteString,
                        urlHtml200.absoluteString,
                        urlXml200.absoluteString,
                        urlGood.absoluteString
                    ],
                    "headers": ["Accept-Encoding": "identity"],
                    "partFilePath": audioPartURL.path,
                    "stateFilePath": audioPartURL.path + ".vdstate",
                    "finalFilePath": audioFinalURL.path,
                    "totalBytes": 0,
                    "maxChunkBytes": 0,
                    "wholeFile": true,
                    "remainingRanges": [
                        ["streamIndex": 0, "startOffset": 0, "endOffset": -1]
                    ]
                ]
            ]
        ]
        let runtime = WholeFileStubPythonRuntime(exportPayload: exportPayload, videoStateURL: nil)

        let transfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: runtime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            paths: paths,
            sessionConfiguration: sessionConfig
        )

        let scheduled = try await transfer.prepareHandoff(taskID: taskID)
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertTrue(scheduled[0].isWholeFile)

        let deadline = Date().addingTimeInterval(10.0)
        var completed: [BackgroundChunkRecord] = []
        while Date() < deadline {
            completed = try await store.fetchChunks(taskID: taskID, states: [.completed])
            if completed.count == 1 && completed[0].localFilePath == nil {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(completed.count, 1, "Whole-file chunk should succeed on 4th candidate URL after rejecting 403/HTML/XML")

        // Verify all 4 candidates were attempted in order.
        XCTAssertEqual(WholeFileMockURLProtocol.recordedRequests(for: url403).count, 1)
        XCTAssertEqual(WholeFileMockURLProtocol.recordedRequests(for: urlHtml200).count, 1)
        XCTAssertEqual(WholeFileMockURLProtocol.recordedRequests(for: urlXml200).count, 1)
        XCTAssertEqual(WholeFileMockURLProtocol.recordedRequests(for: urlGood).count, 1)

        // Verify valid binary audio payload landed at `finalPath` and reconciles cleanly.
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioFinalURL.path))
        XCTAssertEqual(Self.sha256Hex(of: try Data(contentsOf: audioFinalURL)), Self.sha256Hex(of: goodAudioBytes))

        let reconciled = try await transfer.reconcilePendingChunks(forTaskID: taskID)
        XCTAssertEqual(reconciled, 1)
        let imports = await runtime.recordedImports
        XCTAssertEqual(imports.count, 1)
        XCTAssertEqual(imports[0]["completed_whole_files"] as? [String], [audioFinalURL.path])
    }

    func testExactWholeFileRetryRejectsShortBody() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-WholeFileEmpty-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = NoopNotifier()

        let taskID = "whole-file-short-task"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let audioFinalURL = workDir.appendingPathComponent("empty.m4s", isDirectory: false)
        let audioPartURL = workDir.appendingPathComponent("empty.m4s.part", isDirectory: false)

        try await store.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "整文件重试长度检查",
            platform: "B站",
            optionLabel: "音频",
            status: .running,
            workDirectory: workDir.path
        ))

        let shortURL = URL(string: "https://cdn-short.test/audio.m4s")!
        try Data("ABCDxxxx".utf8).write(to: audioPartURL)
        let firstURL = URL(string: "https://cdn-fail.test/audio.m4s")!
        WholeFileMockURLProtocol.register(url: firstURL) { _ in (403, Data()) }
        defer { WholeFileMockURLProtocol.unregister(url: firstURL) }
        WholeFileMockURLProtocol.register(url: shortURL) { _ in (200, Data("ABCD".utf8)) }
        defer { WholeFileMockURLProtocol.unregister(url: shortURL) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [WholeFileMockURLProtocol.self]

        let exportPayload: [String: Any] = [
            "taskID": taskID,
            "supportsBackgroundHandoff": true,
            "streams": [
                [
                    "streamIndex": 0,
                    "urlCandidates": [firstURL.absoluteString, shortURL.absoluteString],
                    "headers": [:],
                    "partFilePath": audioPartURL.path,
                    "stateFilePath": audioPartURL.path + ".vdstate",
                    "totalBytes": 8, "wholeFile": true,
                    "maxChunkBytes": 0,
                    "remainingRanges": [["streamIndex": 0, "startOffset": 0, "endOffset": -1]]
                ]
            ]
        ]
        let runtime = WholeFileStubPythonRuntime(exportPayload: exportPayload, videoStateURL: nil)
        let transfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: runtime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            paths: paths,
            sessionConfiguration: sessionConfig
        )

        _ = try await transfer.prepareHandoff(taskID: taskID)

        let deadline = Date().addingTimeInterval(1.5)
        var failed: [BackgroundChunkRecord] = []
        while Date() < deadline {
            failed = try await store.fetchChunks(taskID: taskID, states: [.failed])
            if failed.count == 1 && !WholeFileMockURLProtocol.recordedRequests(for: shortURL).isEmpty { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(failed.count, 1)
        XCTAssertEqual(WholeFileMockURLProtocol.recordedRequests(for: shortURL).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioFinalURL.path))
        XCTAssertEqual(try Data(contentsOf: audioPartURL), Data("ABCDxxxx".utf8))
        let reconciled = try await transfer.reconcilePendingChunks(forTaskID: taskID)
        XCTAssertEqual(reconciled, 0)
        let imports = await runtime.recordedImports
        XCTAssertTrue(imports.isEmpty)
    }

    func testWholeFileRejectsZeroBytePayloadAndDoesNotLeaveFinalFile() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-WholeFileEmpty-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = try GRDBDownloadStore(paths: paths)
        let progressStore = LiveProgressStore()
        let netGuard = LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false)
        let notifier = NoopNotifier()

        let taskID = "whole-file-empty-task"
        let workDir = paths.workDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let audioFinalURL = workDir.appendingPathComponent("empty.m4s", isDirectory: false)
        let audioPartURL = workDir.appendingPathComponent("empty.m4s.part", isDirectory: false)

        try await store.upsertTask(DownloadTaskRecord(
            id: taskID,
            title: "零字节整文件拒绝测试",
            platform: "B站",
            optionLabel: "音频",
            status: .running,
            workDirectory: workDir.path
        ))

        let emptyURL = URL(string: "https://cdn-empty.test/audio.m4s")!
        WholeFileMockURLProtocol.register(url: emptyURL) { _ in (200, Data()) }
        defer { WholeFileMockURLProtocol.unregister(url: emptyURL) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [WholeFileMockURLProtocol.self]

        let exportPayload: [String: Any] = [
            "taskID": taskID,
            "supportsBackgroundHandoff": true,
            "streams": [
                [
                    "streamIndex": 0,
                    "urlCandidates": [emptyURL.absoluteString],
                    "headers": [:],
                    "partFilePath": audioPartURL.path,
                    "stateFilePath": audioPartURL.path + ".vdstate",
                    "totalBytes": 0,
                    "maxChunkBytes": 0,
                    "remainingRanges": [["streamIndex": 0, "startOffset": 0, "endOffset": -1]]
                ]
            ]
        ]
        let runtime = WholeFileStubPythonRuntime(exportPayload: exportPayload, videoStateURL: nil)
        let transfer = LiveBackgroundTransfer(
            store: store,
            pythonRuntime: runtime,
            progressStore: progressStore,
            netGuard: netGuard,
            notifier: notifier,
            paths: paths,
            sessionConfiguration: sessionConfig
        )

        _ = try await transfer.prepareHandoff(taskID: taskID)

        let deadline = Date().addingTimeInterval(5.0)
        var failed: [BackgroundChunkRecord] = []
        while Date() < deadline {
            failed = try await store.fetchChunks(taskID: taskID, states: [.failed])
            if failed.count == 1 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(failed.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioFinalURL.path))
        let reconciled = try await transfer.reconcilePendingChunks(forTaskID: taskID)
        XCTAssertEqual(reconciled, 0)
        let imports = await runtime.recordedImports
        XCTAssertTrue(imports.isEmpty)
    }

    func testLooksLikeErrorPageSniffingCases() {
        var bomHTML = Data([0xEF, 0xBB, 0xBF])
        bomHTML.append(Data("  <!DOCTYPE html><html></html>".utf8))
        XCTAssertTrue(LiveBackgroundTransfer.looksLikeErrorPage(head: bomHTML))
        XCTAssertTrue(LiveBackgroundTransfer.looksLikeErrorPage(head: Data("\n\t<HTML><title>错误</title>".utf8)))
        XCTAssertTrue(LiveBackgroundTransfer.looksLikeErrorPage(head: Data(" <?xml version=\"1.0\"?><Error/>".utf8)))

        // Real MP4/fMP4 header (ftyp box) must not be flagged.
        let mp4Header = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D])
        XCTAssertFalse(LiveBackgroundTransfer.looksLikeErrorPage(head: mp4Header))
        // A busy server answers with one sentence, and a Wi-Fi login page can start in other ways.
        for reply in [#"{"code":-503,"message":"系统繁忙"}"#, "Too many requests", "<head><title>Wi-Fi</title>"] {
            XCTAssertTrue(LiveBackgroundTransfer.looksLikeErrorPage(head: Data(reply.utf8)), reply)
        }
        XCTAssertFalse(LiveBackgroundTransfer.looksLikeErrorPage(head: Data("#".utf8)))
        XCTAssertFalse(LiveBackgroundTransfer.looksLikeErrorPage(head: Data(String(repeating: "x", count: 1_024).utf8)))
    }

    // MARK: - Helpers

    private static func deterministicData(size: Int, seed: UInt64) -> Data {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { rawBuffer in
            let ptr = rawBuffer.bindMemory(to: UInt8.self)
            // Start with MP4 `ftyp` magic so content is unmistakably binary media.
            let magic: [UInt8] = [0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]
            var state = seed
            for i in 0..<size {
                if i < magic.count {
                    ptr[i] = magic[i]
                } else {
                    state = state &* 6364136223846793005 &+ 1442695040888963407
                    ptr[i] = UInt8((state >> 56) & 0xFF)
                }
            }
        }
        return data
    }

    private static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Local Test Doubles (zero coupling with LiveBackgroundTransferTests.swift)

private actor WholeFileStubPythonRuntime: PythonRuntime {
    private let exportPayload: [String: Any]
    private let videoStateURL: URL?
    private(set) var recordedImports: [[String: Any]] = []

    init(exportPayload: [String: Any], videoStateURL: URL?) {
        self.exportPayload = exportPayload
        self.videoStateURL = videoStateURL
    }

    func start() async throws {}

    func preload() async throws -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13.0", ytdlpVersion: "2026.01.01", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13.0", ytdlpVersion: "2026.01.01", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        switch function {
        case PythonBridgeFunction.handoffExport:
            let data = try JSONSerialization.data(withJSONObject: ["ok": true, "data": exportPayload], options: [])
            return String(decoding: data, as: UTF8.self)
        case PythonBridgeFunction.handoffImport:
            let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
            recordedImports.append(args)
            var completed = args["completed_whole_files"] as? [String] ?? []
            if let videoStateURL,
               let rawRanges = args["done_ranges"] as? [[String: Any]],
               !rawRanges.isEmpty {
                let done = rawRanges.map { item in
                    HandoffDoneRange(
                        partFilePath: (item["part_file_path"] as? String) ?? "",
                        startOffset: (item["start_offset"] as? NSNumber)?.int64Value ?? 0,
                        endOffset: (item["end_offset"] as? NSNumber)?.int64Value ?? 0
                    )
                }
                let snap = try VDStateFile.subtractCompletedRanges(done, in: videoStateURL)
                if snap.isComplete, let path = done.first?.partFilePath {
                    completed.append(LiveBackgroundTransfer.finalFilePath(forPartPath: path))
                }
            }
            let wholeFiles = (args["completed_whole_files"] as? [String]) ?? []
            let resp: [String: Any] = [
                "ok": true,
                "data": [
                    "updatedFiles": wholeFiles.count + ((args["done_ranges"] as? [[String: Any]])?.count ?? 0),
                    "completedFiles": completed,
                    "remainingBytes": 0
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: resp, options: [])
            return String(decoding: data, as: UTF8.self)
        default:
            return #"{"ok":true,"data":{}}"#
        }
    }

    func cancelTask(taskID: String) async {}
}

private final class WholeFileMockURLProtocol: URLProtocol {
    typealias Handler = (URLRequest) -> (statusCode: Int, body: Data)

    private static let lock = NSLock()
    private static var handlers: [URL: Handler] = [:]
    private static var requestsByURL: [URL: [URLRequest]] = [:]

    static func register(url: URL, handler: @escaping Handler) {
        lock.lock()
        handlers[url] = handler
        requestsByURL[url] = []
        lock.unlock()
    }

    static func unregister(url: URL) {
        lock.lock()
        handlers.removeValue(forKey: url)
        requestsByURL.removeValue(forKey: url)
        lock.unlock()
    }

    static func recordedRequests(for url: URL) -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requestsByURL[url] ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        lock.lock()
        defer { lock.unlock() }
        return handlers[url] != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler: Handler? = Self.lock.withLock {
            Self.requestsByURL[url, default: []].append(request)
            return Self.handlers[url]
        }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let (statusCode, body) = handler(request)
        var headers = ["Content-Length": "\(body.count)"]
        if statusCode == 206, let range = request.value(forHTTPHeaderField: "Range") {
            headers["Content-Range"] = "bytes \(range.dropFirst(6))/1000000"
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
