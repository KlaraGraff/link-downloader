import Foundation
import XCTest
@testable import CoreKit

private final class MockPyHostTransport: PyHostTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var startCount = 0
    private var startRanOnMainThread = false
    private var hostHandler: (@Sendable (String, String) -> String)?
    private var activeByFn: [String: Int] = [:]
    private var peakByFn: [String: Int] = [:]
    private var recordedCalls: [(fn: String, argsJSON: String)] = []
    private var handler: (@Sendable (_ fn: String, _ argsJSON: String) throws -> String)?

    init(handler: (@Sendable (_ fn: String, _ argsJSON: String) throws -> String)? = nil) {
        self.handler = handler
    }

    func setHandler(_ block: @escaping @Sendable (_ fn: String, _ argsJSON: String) throws -> String) {
        lock.lock()
        handler = block
        lock.unlock()
    }

    func start(pythonHome: String, appSupport: String, caches: String) throws {
        lock.lock()
        startCount += 1
        startRanOnMainThread = Thread.isMainThread
        started = true
        lock.unlock()
    }

    func call(function: String, argsJSON: String) throws -> String {
        lock.lock()
        let isStarted = started
        let block = handler
        recordedCalls.append((function, argsJSON))
        let active = (activeByFn[function] ?? 0) + 1
        activeByFn[function] = active
        peakByFn[function] = max(peakByFn[function] ?? 0, active)
        lock.unlock()

        defer {
            lock.lock()
            activeByFn[function] = max(0, (activeByFn[function] ?? 1) - 1)
            lock.unlock()
        }

        guard isStarted else {
            throw PythonBridgeError.notStarted
        }

        if let block {
            return try block(function, argsJSON)
        }
        return "{\"ok\":true,\"data\":{}}"
    }

    func setHostHandler(_ handler: @escaping @Sendable (String, String) -> String) {
        lock.lock()
        hostHandler = handler
        lock.unlock()
    }

    func invokeHost(kind: String, payloadJSON: String) -> String {
        lock.lock()
        let cb = hostHandler
        lock.unlock()
        return cb?(kind, payloadJSON) ?? "{\"ok\":false}"
    }

    var stats: (startCount: Int, startOnMain: Bool, peakByFn: [String: Int], calls: [(fn: String, argsJSON: String)]) {
        lock.lock()
        defer { lock.unlock() }
        return (startCount, startRanOnMainThread, peakByFn, recordedCalls)
    }
}

final class EmbeddedPythonRuntimeTests: XCTestCase {
    private func makeTempPaths() -> StoragePaths {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("corekit-rt-\(UUID().uuidString)", isDirectory: true)
        return StoragePaths(
            applicationSupport: root.appendingPathComponent("AppSupport", isDirectory: true),
            documents: root.appendingPathComponent("Docs", isDirectory: true),
            caches: root.appendingPathComponent("Caches", isDirectory: true)
        )
    }

    func testCallBeforeStartThrowsNotStarted() async {
        let transport = MockPyHostTransport()
        let runtime = EmbeddedPythonRuntime(
            transport: transport,
            paths: makeTempPaths(),
            pythonHome: "/tmp/python"
        )
        do {
            _ = try await runtime.call(function: PythonBridgeFunction.diagnostics, argsJSON: "{}")
            XCTFail("Expected PythonBridgeError.notStarted")
        } catch let error as PythonBridgeError {
            XCTAssertEqual(error, .notStarted)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testStartRunsOffMainThreadAndIsIdempotent() async throws {
        let diagJSON = """
        {"ok":true,"data":{"pythonVersion":"3.13.3","ytdlpVersion":"2026.12.12","extractorCount":1750,"preloadDurationMs":420,"isReady":true,"coreOverrideActive":false}}
        """
        let transport = MockPyHostTransport { fn, _ in
            switch fn {
            case PythonBridgeFunction.initialize, PythonBridgeFunction.diagnostics, PythonBridgeFunction.preload:
                return diagJSON
            default:
                return "{\"ok\":true,\"data\":{}}"
            }
        }
        let runtime = EmbeddedPythonRuntime(
            transport: transport,
            paths: makeTempPaths(),
            pythonHome: "/tmp/python"
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { try await runtime.start() }
            }
            try await group.waitForAll()
        }

        let stats = transport.stats
        XCTAssertEqual(stats.startCount, 1)
        XCTAssertFalse(stats.startOnMain, "pyhost_start must never run on main thread")

        let diag = await runtime.diagnostics()
        XCTAssertTrue(diag.isReady)
        XCTAssertEqual(diag.pythonVersion, "3.13.3")
        XCTAssertEqual(diag.ytdlpVersion, "2026.12.12")
        XCTAssertEqual(diag.extractorCount, 1750)
    }

    func testACallerThatJoinsAStartCanCallAtOnce() async throws {
        for _ in 0..<200 {
            let runtime = EmbeddedPythonRuntime(
                transport: MockPyHostTransport { _, _ in usleep(500); return "{\"ok\":true,\"data\":{}}" },
                paths: makeTempPaths(),
                pythonHome: "/tmp/python"
            )
            let launch = Task.detached(priority: .background) { try await runtime.start() }
            let joining = (0..<4).map { _ in
                Task.detached(priority: .userInitiated) {
                    try await runtime.start()
                    _ = try await runtime.call(function: PythonBridgeFunction.extractMotionVideo, argsJSON: "{}")
                }
            }
            for task in joining { try await task.value }
            try await launch.value
        }
    }

    func testParseConcurrencyCapsGeneralAt3AndQueuedAt1() async throws {
        let transport = MockPyHostTransport { fn, _ in
            if fn == PythonBridgeFunction.parse {
                usleep(80_000)
                return "{\"ok\":true,\"data\":{\"key\":\"k1\",\"title\":\"T\",\"options\":[]}}"
            }
            return "{\"ok\":true,\"data\":{\"pythonVersion\":\"3.13\",\"ytdlpVersion\":\"2026.12.12\",\"extractorCount\":0,\"preloadDurationMs\":0,\"isReady\":true}}"
        }
        let runtime = EmbeddedPythonRuntime(
            transport: transport,
            paths: makeTempPaths(),
            pythonHome: "/tmp/python",
            maxConcurrentParses: 3
        )
        try await runtime.start()

        try await withThrowingTaskGroup(of: String.self) { group in
            for i in 0..<6 {
                group.addTask {
                    try await runtime.call(
                        function: PythonBridgeFunction.parse,
                        argsJSON: "{\"url\":\"https://example.com/\(i)\",\"needs_queue\":false}"
                    )
                }
            }
            for try await _ in group {}
        }
        let generalPeak = transport.stats.peakByFn[PythonBridgeFunction.parse] ?? 0
        XCTAssertGreaterThanOrEqual(generalPeak, 2)
        XCTAssertLessThanOrEqual(generalPeak, 3)

        // Now verify needs_queue=true parses run strictly 1 at a time.
        let queuedTransport = MockPyHostTransport { fn, _ in
            if fn == PythonBridgeFunction.parse {
                usleep(60_000)
                return "{\"ok\":true,\"data\":{\"key\":\"dy\",\"title\":\"DY\",\"options\":[]}}"
            }
            return "{\"ok\":true,\"data\":{\"pythonVersion\":\"3.13\",\"ytdlpVersion\":\"2026.12.12\",\"extractorCount\":0,\"preloadDurationMs\":0,\"isReady\":true}}"
        }
        let queuedRuntime = EmbeddedPythonRuntime(
            transport: queuedTransport,
            paths: makeTempPaths(),
            pythonHome: "/tmp/python"
        )
        try await queuedRuntime.start()

        try await withThrowingTaskGroup(of: String.self) { group in
            for i in 0..<3 {
                group.addTask {
                    try await queuedRuntime.call(
                        function: PythonBridgeFunction.parse,
                        argsJSON: "{\"url\":\"https://www.douyin.com/video/\(i)\",\"needs_queue\":true}"
                    )
                }
            }
            for try await _ in group {}
        }
        XCTAssertEqual(queuedTransport.stats.peakByFn[PythonBridgeFunction.parse], 1)
    }

    func testDownloadConcurrencyLimitAndImmediateCancellationBypass() async throws {
        let cancelFlag = NSLock()
        var cancelledTasks: Set<String> = []

        let transport = MockPyHostTransport { fn, argsJSON in
            if fn == PythonBridgeFunction.cancelTask {
                if let data = argsJSON.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let tid = obj["task_id"] as? String {
                    cancelFlag.lock()
                    cancelledTasks.insert(tid)
                    cancelFlag.unlock()
                }
                return "{\"ok\":true,\"data\":{\"cancelled\":true}}"
            }
            if fn == PythonBridgeFunction.download {
                let data = argsJSON.data(using: .utf8) ?? Data()
                let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                let tid = (obj["task_id"] as? String) ?? ""
                for _ in 0..<40 {
                    cancelFlag.lock()
                    let isCancelled = cancelledTasks.contains(tid)
                    cancelFlag.unlock()
                    if isCancelled {
                        return "{\"ok\":true,\"data\":{\"error\":\"已取消\",\"cancelled\":true}}"
                    }
                    usleep(10_000)
                }
                return "{\"ok\":true,\"data\":{\"files\":[\"/tmp/a.mp4\"]}}"
            }
            return "{\"ok\":true,\"data\":{\"pythonVersion\":\"3.13\",\"ytdlpVersion\":\"2026.12.12\",\"extractorCount\":0,\"preloadDurationMs\":0,\"isReady\":true}}"
        }

        let runtime = EmbeddedPythonRuntime(
            transport: transport,
            paths: makeTempPaths(),
            pythonHome: "/tmp/python",
            maxConcurrentDownloads: 2
        )
        try await runtime.start()

        let t1 = Task {
            try await runtime.call(function: PythonBridgeFunction.download, argsJSON: "{\"task_id\":\"t1\"}")
        }
        let t2 = Task {
            try await runtime.call(function: PythonBridgeFunction.download, argsJSON: "{\"task_id\":\"t2\"}")
        }
        let t3 = Task {
            try await runtime.call(function: PythonBridgeFunction.download, argsJSON: "{\"task_id\":\"t3\"}")
        }

        try await Task.sleep(nanoseconds: 40_000_000)
        // Cancel must bypass the busy download semaphore immediately.
        await runtime.cancelTask(taskID: "t1")
        await runtime.cancelTask(taskID: "t2")
        await runtime.cancelTask(taskID: "t3")

        let r1 = try await t1.value
        _ = try await t2.value
        _ = try await t3.value

        XCTAssertTrue(r1.contains("\"cancelled\":true"))
        let peakDL = transport.stats.peakByFn[PythonBridgeFunction.download] ?? 0
        XCTAssertLessThanOrEqual(peakDL, 2)
    }

    func testEnvelopeErrorMapping() async throws {
        let transport = MockPyHostTransport { fn, _ in
            switch fn {
            case PythonBridgeFunction.initialize:
                return "{\"ok\":true,\"data\":{\"pythonVersion\":\"3.13\",\"ytdlpVersion\":\"2026.12.12\",\"extractorCount\":0,\"preloadDurationMs\":0,\"isReady\":true}}"
            case "nonexistent_fn":
                return "{\"ok\":false,\"code\":\"unknown_function\",\"error\":\"not registered\"}"
            case "boom":
                return "{\"ok\":false,\"code\":\"RuntimeError\",\"error\":\"boom failure\"}"
            default:
                return "{\"ok\":true,\"data\":{}}"
            }
        }
        let runtime = EmbeddedPythonRuntime(
            transport: transport,
            paths: makeTempPaths(),
            pythonHome: "/tmp/python"
        )
        try await runtime.start()

        do {
            _ = try await runtime.call(function: "nonexistent_fn", argsJSON: "{}")
            XCTFail("Expected unknownFunction error")
        } catch let err as PythonBridgeError {
            XCTAssertEqual(err, .unknownFunction("nonexistent_fn"))
        }

        do {
            _ = try await runtime.call(function: "boom", argsJSON: "{}")
            XCTFail("Expected remoteError")
        } catch let err as PythonBridgeError {
            XCTAssertEqual(err, .remoteError(code: "RuntimeError", message: "boom failure"))
        }
    }

    func testHostServicesCallbacksCryptoCapsProgressAndNotes() async throws {
        let keychain = KeychainStore.inMemory()
        let progressStore = FakeProgressStore()
        let host = HostServicesImpl(keychainStore: keychain, progressStore: progressStore)
        let callback = host.makePyHostCallback()

        // 1. Crypto callback round-trip
        let plainB64 = Data("SESSDATA=secret_token_123".utf8).base64EncodedString()
        let encRaw = callback(HostCallbackKind.cryptoEncrypt, "{\"b64\":\"\(plainB64)\"}")
        let encDict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encRaw.utf8)) as? [String: Any])
        XCTAssertEqual(encDict["ok"] as? Bool, true)
        let cipherB64 = try XCTUnwrap(encDict["b64"] as? String)
        XCTAssertNotEqual(cipherB64, plainB64)

        let decRaw = callback(HostCallbackKind.cryptoDecrypt, "{\"b64\":\"\(cipherB64)\"}")
        let decDict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(decRaw.utf8)) as? [String: Any])
        XCTAssertEqual(decDict["ok"] as? Bool, true)
        XCTAssertEqual(decDict["b64"] as? String, plainB64)

        // 2. MediaCaps callback: VP9 must always be excluded on iOS
        let vp9Raw = callback(HostCallbackKind.capsContainerFor, "{\"codec\":\"vp9\",\"width\":3840,\"height\":2160,\"fps\":60,\"hdr\":false}")
        let vp9Dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(vp9Raw.utf8)) as? [String: Any])
        XCTAssertEqual(vp9Dict["container"] as? String, "")

        let h264Raw = callback(HostCallbackKind.capsContainerFor, "{\"codec\":\"h264\",\"width\":1920,\"height\":1080,\"fps\":30,\"hdr\":false}")
        let h264Dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(h264Raw.utf8)) as? [String: Any])
        XCTAssertEqual(h264Dict["container"] as? String, "mp4")

        // 3. Parse note callback
        let noteLock = NSLock()
        var receivedNotes: [String] = []
        host.registerParseNoteHandler(cardID: "card-1") { text in
            noteLock.lock()
            receivedNotes.append(text)
            noteLock.unlock()
            return text != "stop"
        }
        let alive1 = callback(HostCallbackKind.parseNote, "{\"card_id\":\"card-1\",\"text\":\"retrying\"}")
        let alive2 = callback(HostCallbackKind.parseNote, "{\"card_id\":\"card-1\",\"text\":\"stop\"}")
        XCTAssertTrue(alive1.contains("\"alive\":true"))
        XCTAssertTrue(alive2.contains("\"alive\":false"))
        noteLock.lock()
        XCTAssertEqual(receivedNotes, ["retrying", "stop"])
        noteLock.unlock()
        host.unregisterParseNoteHandler(cardID: "card-1")

        // 4. Download progress callback writes normalized video:<taskID> key into ProgressStore
        let progAck = callback(
            HostCallbackKind.progressDownload,
            "{\"task_id\":\"task-99\",\"done\":500,\"total\":1000,\"speed\":250,\"stage\":\"视频 1/2\"}"
        )
        XCTAssertEqual(progAck, "{\"ok\":true}")
        try await Task.sleep(nanoseconds: 50_000_000)
        let snap = await progressStore.snapshot()
        let entry = try XCTUnwrap(snap["video:task-99"])
        XCTAssertEqual(entry.downloadedBytes, 500)
        XCTAssertEqual(entry.totalBytes, 1000)
        XCTAssertEqual(entry.fractionCompleted, 0.5, accuracy: 0.001)
        XCTAssertEqual(entry.stageLabel, "视频 1/2")
    }

    func testSetProxyDispatchesBridgeFunctionWhenStarted() async throws {
        let transport = MockPyHostTransport { fn, _ in
            if fn == PythonBridgeFunction.initialize {
                return "{\"ok\":true,\"data\":{\"pythonVersion\":\"3.13.3\",\"ytdlpVersion\":\"2026.12.12\",\"extractorCount\":0,\"preloadDurationMs\":0,\"isReady\":true}}"
            }
            return "{\"ok\":true,\"data\":{}}"
        }
        let runtime = EmbeddedPythonRuntime(
            transport: transport,
            paths: makeTempPaths(),
            pythonHome: "/tmp/python"
        )

        // Calling before start is a safe no-op.
        await runtime.setProxy("http://127.0.0.1:7890")
        XCTAssertTrue(transport.stats.calls.isEmpty)

        try await runtime.start()
        await runtime.setProxy("socks5://127.0.0.1:1080")
        await runtime.setProxy("")

        let proxyCalls = transport.stats.calls.filter { $0.fn == PythonBridgeFunction.setProxy }
        XCTAssertEqual(proxyCalls.count, 2)
        XCTAssertTrue(proxyCalls[0].argsJSON.contains("socks5:\\/\\/127.0.0.1:1080") || proxyCalls[0].argsJSON.contains("socks5://127.0.0.1:1080"))
        XCTAssertTrue(proxyCalls[1].argsJSON.contains("\"proxy\":\"\""))
    }
}
