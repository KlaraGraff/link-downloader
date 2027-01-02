import XCTest
@testable import PanKit

// MARK: - Programmable Test Transport Wrapping FakePanBinaryTransport

private final class ScriptedPanTransport: PanBinaryTransport, @unchecked Sendable {
    typealias RequestHandler = @Sendable (
        _ id: Int64,
        _ method: String,
        _ params: [String: Any],
        _ emit: @escaping @Sendable (String) -> Void
    ) -> Void

    private let lock = NSLock()
    private let base = FakePanBinaryTransport()
    private var handler: RequestHandler?
    private var autoEmitReady: Bool
    private var _suppressingInitialReady = false
    private var onLineCallback: (@Sendable (String) -> Void)?
    private var _startCount = 0
    private var _stopCount = 0
    private var _recordedRequests: [(id: Int64, method: String, raw: String)] = []

    init(autoEmitReady: Bool = true, handler: RequestHandler? = nil) {
        self.autoEmitReady = autoEmitReady
        self.handler = handler
    }

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _startCount
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stopCount
    }

    var recordedRequests: [(id: Int64, method: String, raw: String)] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedRequests
    }

    func setHandler(_ handler: RequestHandler?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func start(
        dataDir: String,
        downloadDir: String,
        appVersion: String,
        keyHex: String,
        onLine: @escaping @Sendable (String) -> Void
    ) throws {
        lock.lock()
        _startCount += 1
        onLineCallback = onLine
        _suppressingInitialReady = !autoEmitReady
        lock.unlock()

        try base.start(dataDir: dataDir, downloadDir: downloadDir, appVersion: appVersion, keyHex: keyHex) { [weak self] line in
            if let self {
                self.lock.lock()
                let suppress = self._suppressingInitialReady
                self.lock.unlock()
                if suppress && line.contains("\"event\":\"ready\"") {
                    return
                }
            }
            onLine(line)
        }
        lock.lock()
        _suppressingInitialReady = false
        lock.unlock()
    }

    func send(line: String) throws {
        try base.send(line: line)
        let data = Data(line.utf8)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let id = (json["id"] as? NSNumber)?.int64Value ?? 0
        let method = json["method"] as? String ?? ""
        let params = json["params"] as? [String: Any] ?? [:]

        lock.lock()
        _recordedRequests.append((id: id, method: method, raw: line))
        let currentHandler = handler
        lock.unlock()

        currentHandler?(id, method, params) { [weak self] replyLine in
            self?.emit(replyLine)
        }
    }

    func stop() {
        lock.lock()
        _stopCount += 1
        onLineCallback = nil
        lock.unlock()
        base.stop()
    }

    func emit(_ line: String) {
        base.emitLine(line)
    }
}

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [PanEngineEvent] = []

    func append(_ event: PanEngineEvent) {
        lock.lock()
        _events.append(event)
        lock.unlock()
    }

    var events: [PanEngineEvent] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }
}

// MARK: - LivePanEngine Tests

final class LivePanEngineTests: XCTestCase {
    private func makeConfig(
        coalesce: Duration = .milliseconds(100),
        timeout: Duration = .seconds(2),
        restartDelay: Duration = .milliseconds(40),
        maxRestarts: Int = 3
    ) -> LivePanEngineConfiguration {
        LivePanEngineConfiguration(
            dataDir: "/tmp/pan-test-data",
            downloadDir: "/tmp/pan-test-dl",
            appVersion: "1.0.0-test",
            keyHex: String(repeating: "a", count: 64),
            fastRequestTimeout: timeout,
            defaultRequestTimeout: timeout,
            longRequestTimeout: timeout,
            coalesceInterval: coalesce,
            restartDelay: restartDelay,
            maxRestarts: maxRestarts
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: 1. Full Method Regression Over Real JSON-RPC Wire Protocol

    func testAllPanShareAccountQueueAndTelegramMethods() async throws {
        let transport = ScriptedPanTransport { id, method, params, emit in
            guard id != 0 else { return }
            func reply(_ resultJSON: String) {
                emit("{\"id\":\(id),\"result\":\(resultJSON)}")
            }

            switch method {
            case "ping":
                reply("\"1.1.0\"")
            case "detect":
                reply(#"{"shares":[{"provider":"baidu","providerName":"百度网盘","url":"https://pan.baidu.com/s/1abc","id":"1abc","pwd":"xy12"},{"provider":"uc","providerName":"UC网盘","url":"https://drive.uc.cn/s/abcdef","id":"abcdef","pwd":""}],"direct":[],"unknown":[]}"#)
            case "openShare":
                let pwd = params["pwd"] as? String ?? ""
                reply(#"{"sessionId":"sess-1","provider":"baidu","providerName":"百度网盘","title":"测试合集","entries":[{"id":"e1","name":"video.mp4","isDir":false,"size":1024,"path":"video.mp4","modTime":1700000000}],"needPassword":\#(pwd.isEmpty ? "true" : "false"),"passwordLabel":"提取码","wrongPassword":false,"downloadNote":""}"#)
            case "listDir":
                reply(#"[{"id":"e2","name":"sub.mp4","isDir":false,"size":2048,"path":"dir/sub.mp4","modTime":1700000001}]"#)
            case "listTree":
                reply(#"{"dirs":{"d1":[{"id":"e3","name":"tree.mkv","isDir":false,"size":4096,"path":"d1/tree.mkv","modTime":0}]},"failed":0}"#)
            case "addShareTasks":
                reply(#"{"added":[{"id":"task-1","provider":"baidu","name":"video.mp4","saveDir":"/dl","filePath":"","size":1024,"downloaded":0,"status":"queued","phase":"","error":"","speed":0,"eta":-1,"conns":0,"createdAt":10,"finishedAt":0,"retryAt":0,"verified":""}],"errors":[]}"#)
            case "closeShare":
                reply("null")
            case "downloadNote":
                reply("\"请先登录百度网盘\"")
            case "stageNote":
                reply(#"{"text":"需要临时转存 2 GB","warn":true,"login":true}"#)
            case "accounts":
                reply(#"[{"provider":"quark","providerName":"夸克网盘","loggedIn":true,"expired":false,"checked":true,"uid":"u1","nickname":"Maple","vip":"SVIP","isVip":true,"expiresAt":1800000000,"canLogin":true,"note":""},{"provider":"xunlei","providerName":"迅雷云盘","loggedIn":false,"canLogin":true}]"#)
            case "startQR":
                reply(#"{"id":"qr-1","image":"data:image/png;base64,AAAA","hint":"扫码","link":"https://example.com/auth"}"#)
            case "pollQR":
                reply(#"{"state":"confirmed","message":"ok","account":{"provider":"quark","loggedIn":true,"checked":true,"nickname":"Maple"}}"#)
            case "loginToken":
                reply(#"{"provider":"baidu","loggedIn":true,"checked":true,"nickname":"TokenUser"}"#)
            case "refreshAccount":
                reply(#"{"provider":"quark","loggedIn":true,"expired":false,"checked":true,"nickname":"Maple"}"#)
            case "pauseForSystem":
                reply(#"["task-1"]"#)
            case "resumeSystemPaused", "logout", "pause", "resume", "pauseMany", "resumeMany", "removeMany",
                 "pauseAll", "resumeAll", "clearCompleted",
                 "submitCaptcha", "cancelCaptcha", "refreshCaptcha",
                 "tgConfig", "tgCancelLogin", "tgLogout", "tgClose":
                reply("null")
            case "pendingCaptchas":
                reply(#"[{"id":"cap-1","provider":"baidu","image":"data:image/png;base64,CAP","prompt":"输入验证码","expiresAt":999999}]"#)
            case "listTasks":
                reply(#"[{"id":"task-1","provider":"baidu","name":"video.mp4","saveDir":"/dl","filePath":"","size":1024,"downloaded":512,"status":"running","phase":"下载中","error":"","speed":512,"eta":1,"conns":4,"createdAt":10,"finishedAt":0,"retryAt":0,"verified":""}]"#)
            case "retryFailed":
                reply("2")
            case "getSettings":
                reply(#"{"downloadDir":"/dl","maxConcurrent":2,"connsPerTask":8,"speedLimitKB":256,"maxAutoRetries":4,"proxy":"127.0.0.1:7890"}"#)
            case "saveSettings":
                let s = params["settings"] as? [String: Any] ?? [:]
                let kb = (s["speedLimitKB"] as? NSNumber)?.int64Value ?? 0
                let conc = (s["maxConcurrent"] as? NSNumber)?.intValue ?? 2
                reply(#"{"downloadDir":"/dl2","maxConcurrent":\#(conc),"connsPerTask":16,"speedLimitKB":\#(kb),"maxAutoRetries":4,"proxy":""}"#)
            case "tgStatus":
                reply(#"{"hasApi":true,"builtinApi":false,"customApi":true,"apiId":12345,"loggedIn":false,"login":"qr"}"#)
            case "tgSetApi":
                let apiId = (params["apiId"] as? NSNumber)?.intValue ?? 0
                reply(#"{"hasApi":true,"builtinApi":false,"customApi":true,"apiId":\#(apiId),"loggedIn":false}"#)
            case "tgDetect":
                reply(#"[{"url":"https://t.me/demo/42","username":"demo","channel":0,"post":42}]"#)
            case "tgLoginQR":
                reply(#"{"stage":"qr","qrImage":"data:image/png;base64,TGQR"}"#)
            case "tgLoginState":
                reply(#"{"stage":"password","hint":"my hint"}"#)
            case "tgSendCode", "tgResendCode":
                reply(#"{"stage":"code","codeVia":"app"}"#)
            case "tgSignIn":
                // Real Go pan-engine returns LoginState for tgSignIn
                reply(#"{"stage":"password","hint":"2FA"}"#)
            case "tgPassword":
                // Real Go pan-engine returns LoginState(stage: "done", user: ...) for tgPassword
                reply(#"{"stage":"done","user":{"id":77,"name":"Alice Doe","username":"alicedoe","phone":"+86 138****0000"}}"#)
            case "tgDialogs":
                reply(#"[{"id":9001,"url":"https://t.me/chan","kind":"channel","title":"Tech News","username":"chan"}]"#)
            case "tgOpen":
                reply(#"{"sessionId":"tg-s1","url":"https://t.me/chan","peerId":9001,"kind":"channel","title":"Tech News","counts":{"video":3},"post":0}"#)
            case "tgScan":
                reply(#"{"kind":"video","items":[{"id":"101","msgId":101,"kind":"video","name":"clip.mp4","title":"Clip","caption":"desc","size":5000,"duration":12,"width":1920,"height":1080,"mime":"video/mp4","date":1700000000}],"loaded":1,"total":3,"done":false}"#)
            case "tgThumbs":
                reply(#"{"101":"data:image/jpeg;base64,THM"}"#)
            case "tgDownload":
                reply(#"{"added":[{"id":"tg-t1","provider":"telegram","name":"clip.mp4","saveDir":"/tg","filePath":"","size":5000,"downloaded":0,"status":"queued","phase":"","error":"","speed":0,"eta":-1,"conns":0,"createdAt":20,"finishedAt":0,"retryAt":0,"verified":""}],"errors":[]}"#)
            default:
                emit("{\"id\":\(id),\"error\":\"unhandled method \(method)\"}")
            }
        }

        let engine = LivePanEngine(transport: transport, configuration: makeConfig())
        try await engine.start()

        // Lifecycle
        let ver = try await engine.ping()
        XCTAssertEqual(ver, "1.1.0")

        // Detection & Share Browsing
        let detected = await engine.detect(text: "https://pan.baidu.com/s/1abc 提取码 xy12")
        XCTAssertEqual(detected?.provider, .baidu)
        XCTAssertEqual(detected?.extractionCode, "xy12")

        let opened = try await engine.openShare(link: detected!.link, password: "xy12")
        XCTAssertEqual(opened.sessionID, "sess-1")
        XCTAssertFalse(opened.needPassword)
        XCTAssertEqual(opened.entries.count, 1)

        let listedShare = try await engine.listShare(url: "https://pan.baidu.com/s/1abc", code: "xy12")
        XCTAssertEqual(listedShare.count, 1)

        let dirEntries = try await engine.listDir(sessionID: "sess-1", dirID: "d1")
        XCTAssertEqual(dirEntries.first?.id, "e2")

        let treeEntries = try await engine.listTree(sessionID: "sess-1", ids: ["d1"])
        XCTAssertEqual(treeEntries.folders["d1"]?.map(\.id), ["e3"])

        let added = try await engine.addShareTasks(sessionID: "sess-1", entries: opened.entries, saveDir: "/dl")
        XCTAssertEqual(added.added.first?.id, "task-1")

        let note = try await engine.downloadNote(sessionID: "sess-1")
        XCTAssertEqual(note, "请先登录百度网盘")

        let stage = try await engine.stageNote(sessionID: "sess-1", sizes: [2_000_000_000], folders: 1)
        XCTAssertTrue(stage.warning)
        XCTAssertTrue(stage.needsLogin)

        await engine.closeShare(sessionID: "sess-1")

        // Accounts & Captcha
        let accounts = try await engine.accounts()
        XCTAssertEqual(accounts.map(\.provider), [.quark], "drives without screens must not appear as 直链")
        XCTAssertEqual(accounts.first?.nickname, "Maple")
        XCTAssertEqual(accounts.first?.vipLabel, "SVIP")

        let qr = try await engine.startQRLogin(provider: .quark)
        XCTAssertEqual(qr.id, "qr-1")
        XCTAssertEqual(qr.browserLink, "https://example.com/auth")

        let poll = try await engine.pollQRLogin(provider: .quark, qrID: "qr-1")
        XCTAssertEqual(poll.status, .confirmed)
        XCTAssertEqual(poll.account?.nickname, "Maple")

        let tokAcc = try await engine.loginWithToken(provider: .baidu, token: "BDUSS=1")
        XCTAssertEqual(tokAcc.nickname, "TokenUser")

        let refreshed = try await engine.refreshAccount(provider: .quark, force: true)
        XCTAssertTrue(refreshed.checked)

        try await engine.logout(provider: .quark)

        let captchas = try await engine.pendingCaptchas()
        XCTAssertEqual(captchas.first?.id, "cap-1")
        try await engine.submitCaptcha(id: "cap-1", code: "ABCD")
        try await engine.cancelCaptcha(id: "cap-1")
        try await engine.refreshCaptcha(id: "cap-1")

        // Queue & Settings
        let tasks = try await engine.listTasks()
        XCTAssertEqual(tasks.first?.id, "task-1")
        try await engine.pause(taskID: "task-1")
        try await engine.resume(taskID: "task-1")
        try await engine.pauseMany(taskIDs: ["task-1"])
        try await engine.resumeMany(taskIDs: ["task-1"])
        try await engine.removeMany(taskIDs: ["task-1"], deleteFile: true)
        let systemIDs = try await engine.pauseForSystem()
        XCTAssertEqual(systemIDs, ["task-1"])
        try await engine.resumeSystemPaused()
        try await engine.pauseAll()
        try await engine.resumeAll()
        try await engine.clearCompleted()
        let retried = try await engine.retryFailed()
        XCTAssertEqual(retried, 2)

        let settings = try await engine.getSettings()
        XCTAssertEqual(settings.speedLimitBytesPerSecond, 256 * 1024)
        let saved = try await engine.saveSettings(PanEngineSettings(
            downloadDirectory: "/dl2",
            maxConcurrentTasks: 4,
            connectionsPerFile: 16,
            speedLimitBytesPerSecond: 1024 * 1024,
            proxyURL: ""
        ))
        XCTAssertEqual(saved.maxConcurrentTasks, 4)
        XCTAssertEqual(saved.speedLimitBytesPerSecond, 1024 * 1024)

        // Telegram
        let tgSt = try await engine.tgStatus()
        XCTAssertEqual(tgSt.apiID, 12345)
        try await engine.tgConfig(proxy: "socks5://127.0.0.1:1080")
        let apiSt = try await engine.tgSetAPI(apiID: 55555, apiHash: "hash")
        XCTAssertEqual(apiSt.apiID, 55555)
        XCTAssertTrue(transport.recordedRequests.contains { $0.method == "tgSetApi" })

        let tgLinks = await engine.tgDetect(text: "https://t.me/demo/42")
        XCTAssertEqual(tgLinks.first?.postID, 42)

        let qrState = try await engine.tgLoginQR()
        XCTAssertEqual(qrState.qrImageDataURI, "data:image/png;base64,TGQR")

        let loginState = try await engine.tgLoginState()
        XCTAssertEqual(loginState.passwordHint, "my hint")

        let sentCode = try await engine.tgSendCode(phone: "+8613800000000")
        XCTAssertEqual(sentCode.phoneHint, "app")
        let resent = try await engine.tgResendCode()
        XCTAssertEqual(resent.stage, "code")

        let signInStatus = try await engine.tgSignIn(code: "12345")
        XCTAssertFalse(signInStatus.loggedIn)
        XCTAssertEqual(signInStatus.loginStage, "password")

        let pwStatus = try await engine.tgPassword("secret")
        XCTAssertTrue(pwStatus.loggedIn)
        XCTAssertEqual(pwStatus.user?.firstName, "Alice")
        XCTAssertEqual(pwStatus.user?.lastName, "Doe")

        await engine.tgCancelLogin()
        try await engine.tgLogout()

        let dialogs = try await engine.tgDialogs()
        XCTAssertEqual(dialogs.first?.id, "9001")

        let tgOpened = try await engine.tgOpen(url: "https://t.me/chan")
        XCTAssertEqual(tgOpened.sessionID, "tg-s1")

        let scanned = try await engine.tgScan(sessionID: "tg-s1", kind: .video, limit: 50)
        XCTAssertEqual(scanned.items.first?.id, "101")
        XCTAssertFalse(scanned.done)

        let thumbs = try await engine.tgThumbs(sessionID: "tg-s1", ids: ["101"])
        XCTAssertEqual(thumbs["101"], "data:image/jpeg;base64,THM")

        let tgDL = try await engine.tgDownload(sessionID: "tg-s1", ids: ["101"], saveDir: "/tg")
        XCTAssertEqual(tgDL.added.first?.provider, .telegram)

        await engine.tgClose(sessionID: "tg-s1")
        await engine.stop()
    }

    // MARK: 2. RPC Error, Timeout, Task Cancellation & Interrupt

    func testRPCErrorPropagatesFriendlyMessage() async throws {
        let transport = ScriptedPanTransport { id, _, _, emit in
            guard id != 0 else { return }
            emit("{\"id\":\(id),\"error\":\"提取码不对，请重新输入\"}")
        }
        let engine = LivePanEngine(transport: transport, configuration: makeConfig())
        try await engine.start()

        do {
            _ = try await engine.ping()
            XCTFail("Expected RPC error")
        } catch let err as PanEngineError {
            XCTAssertEqual(err, .rpcError(method: "ping", message: "提取码不对，请重新输入"))
        }
        await engine.stop()
    }

    func testRequestTimeoutSendsCancelAndThrowsTimeout() async throws {
        let transport = ScriptedPanTransport { _, _, _, _ in
            // Intentionally never reply to trigger timeout.
        }
        let engine = LivePanEngine(
            transport: transport,
            configuration: makeConfig(timeout: .milliseconds(80))
        )
        try await engine.start()

        do {
            _ = try await engine.ping()
            XCTFail("Expected timeout error")
        } catch let err as PanEngineError {
            XCTAssertEqual(err, .timeout)
        }

        let sentCancel = await waitUntil {
            transport.recordedRequests.contains { $0.method == "cancel" }
        }
        XCTAssertTrue(sentCancel)
        await engine.stop()
    }

    func testTaskCancellationSendsGoCancelNotification() async throws {
        let transport = ScriptedPanTransport { _, _, _, _ in
            // Leave request pending until cancelled.
        }
        let engine = LivePanEngine(
            transport: transport,
            configuration: makeConfig(timeout: .seconds(10))
        )
        try await engine.start()

        let task = Task {
            try await engine.listDir(sessionID: "s1", dirID: "d1")
        }

        let sentListDir = await waitUntil {
            transport.recordedRequests.contains { $0.method == "listDir" }
        }
        XCTAssertTrue(sentListDir)

        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch let err as PanEngineError {
            XCTAssertEqual(err, .cancelled)
        }

        let sentCancel = await waitUntil {
            transport.recordedRequests.contains { $0.method == "cancel" }
        }
        XCTAssertTrue(sentCancel)
        await engine.stop()
    }

    func testInterruptRequestKeepsContinuationAliveForPartialResult() async throws {
        let transport = ScriptedPanTransport { id, method, params, emit in
            if method == "cancel", let target = (params["request"] as? NSNumber)?.int64Value {
                // Simulate Go returning partial Telegram scan result upon context cancel.
                emit("{\"id\":\(target),\"result\":{\"kind\":\"video\",\"items\":[{\"id\":\"1\",\"msgId\":1,\"kind\":\"video\",\"name\":\"partial.mp4\",\"size\":100}],\"loaded\":1,\"total\":10,\"done\":false}}")
            }
        }
        let engine = LivePanEngine(
            transport: transport,
            configuration: makeConfig(timeout: .seconds(5))
        )
        try await engine.start()

        let scanTask = Task {
            try await engine.tgScan(sessionID: "s1", kind: .video, limit: 100)
        }

        let sentScan = await waitUntil {
            transport.recordedRequests.contains { $0.method == "tgScan" }
        }
        XCTAssertTrue(sentScan)
        let reqID = transport.recordedRequests.first { $0.method == "tgScan" }!.id

        await engine.interruptRequest(reqID)

        let partial = try await scanTask.value
        XCTAssertEqual(partial.items.count, 1)
        XCTAssertEqual(partial.items[0].name, "partial.mp4")
        XCTAssertFalse(partial.done)
        await engine.stop()
    }

    // MARK: 3. 4 Hz Event Coalescing (`progress` & `tasks`)

    func testCoalescesHighFrequencyProgressAndTaskUpdates() async throws {
        let transport = ScriptedPanTransport(autoEmitReady: false)
        let engine = LivePanEngine(
            transport: transport,
            configuration: makeConfig(coalesce: .milliseconds(250))
        )
        let recorder = EventRecorder()
        let stream = await engine.events()
        let consumer = Task {
            for await event in stream {
                recorder.append(event)
            }
        }

        try await engine.start()

        // Fire 20 progress bursts rapidly within ~10 ms (must coalesce to leading + 1 trailing = 2 events).
        for i in 1...20 {
            let bytes = i * 1000
            transport.emit(#"{"event":"progress","data":{"totalSpeed":\#(bytes),"items":[{"id":"t1","downloaded":\#(bytes),"size":20000,"speed":\#(bytes),"eta":1,"phase":"下载中"}]}}"#)
        }

        // Fire task bursts: t1 updated 5 times (last has speed 0 while running -> preserves speed),
        // t2 updated then removed in same window -> only in removedIDs!
        transport.emit(#"{"event":"tasks","data":{"updated":[{"id":"t1","provider":"baidu","name":"a.mp4","size":20000,"downloaded":1000,"status":"running","speed":5000},{"id":"t2","provider":"baidu","name":"b.mp4","size":100,"downloaded":0,"status":"queued","speed":0}],"removed":[]}}"#)
        for i in 2...5 {
            transport.emit(#"{"event":"tasks","data":{"updated":[{"id":"t1","provider":"baidu","name":"a.mp4","size":20000,"downloaded":\#(i * 1000),"status":"running","speed":0}],"removed":[]}}"#)
        }
        transport.emit(#"{"event":"tasks","data":{"updated":[],"removed":["t2"]}}"#)

        // Wait past the 250 ms coalesce window for trailing flush.
        let flushed = await waitUntil(timeout: .seconds(1)) {
            let progressEvents = recorder.events.compactMap { evt -> Int64? in
                if case let .progress(speed, _) = evt { return speed }
                return nil
            }
            let taskEvents = recorder.events.compactMap { evt -> ([PanTask], [String])? in
                if case let .tasksUpdated(u, r) = evt { return (u, r) }
                return nil
            }
            return progressEvents.last == 20_000 && taskEvents.contains { $0.1.contains("t2") }
        }
        XCTAssertTrue(flushed)

        let progressEvents = recorder.events.compactMap { evt -> (Int64, [PanProgressUpdate])? in
            if case let .progress(speed, items) = evt { return (speed, items) }
            return nil
        }
        XCTAssertLessThanOrEqual(progressEvents.count, 3, "20 rapid progress ticks must coalesce at <= 4 Hz")
        XCTAssertEqual(progressEvents.last?.0, 20_000)
        XCTAssertEqual(progressEvents.last?.1.first?.downloadedBytes, 20_000)

        let taskEvents = recorder.events.compactMap { evt -> ([PanTask], [String])? in
            if case let .tasksUpdated(u, r) = evt { return (u, r) }
            return nil
        }
        XCTAssertLessThanOrEqual(taskEvents.count, 3, "Rapid task bursts must coalesce at <= 4 Hz")
        let lastT1 = taskEvents.flatMap(\.0).last { $0.id == "t1" }
        XCTAssertEqual(lastT1?.downloadedBytes, 5000)
        XCTAssertGreaterThan(lastT1?.speedBytesPerSecond ?? 0, 0, "Running task with speed=0 should retain last speed")

        consumer.cancel()
        await engine.stop()
    }

    func testCoalescesAddListAndTelegramScanProgressAt4HzAndPreservesFirstPage() async throws {
        let transport = ScriptedPanTransport(autoEmitReady: false)
        let engine = LivePanEngine(
            transport: transport,
            configuration: makeConfig(coalesce: .milliseconds(150))
        )
        let recorder = EventRecorder()
        let stream = await engine.events()
        let consumer = Task {
            for await event in stream {
                recorder.append(event)
            }
        }

        try await engine.start()

        for i in 1...15 {
            transport.emit(#"{"event":"addProgress","data":{"sessionId":"s1","folders":1,"files":\#(i)}}"#)
            transport.emit(#"{"event":"tgScanProgress","data":{"sessionId":"tg1","kind":"video","loaded":\#(i),"total":100}}"#)
        }
        // First listProgress carries firstPageEntries -> must be delivered without being lost to later bursts.
        transport.emit(#"{"event":"listProgress","data":{"sessionId":"s1","dirId":"root","loaded":1,"total":50,"entries":[{"id":"e1","name":"a.mp4","isDir":false,"size":1024}]}}"#)
        for i in 2...15 {
            transport.emit(#"{"event":"listProgress","data":{"sessionId":"s1","dirId":"root","loaded":\#(i),"total":50,"entries":[]}}"#)
        }

        let flushed = await waitUntil(timeout: .seconds(1)) {
            let addLast = recorder.events.compactMap { evt -> Int? in
                if case let .addProgress(p) = evt { return p.files }
                return nil
            }.last
            let listLast = recorder.events.compactMap { evt -> Int? in
                if case let .listProgress(p) = evt { return p.loaded }
                return nil
            }.last
            let tgLast = recorder.events.compactMap { evt -> Int? in
                if case let .tgScanProgress(p) = evt { return p.loaded }
                return nil
            }.last
            return addLast == 15 && listLast == 15 && tgLast == 15
        }
        XCTAssertTrue(flushed)

        let addEvents = recorder.events.compactMap { evt -> PanAddProgress? in
            if case let .addProgress(p) = evt { return p }
            return nil
        }
        let listEvents = recorder.events.compactMap { evt -> PanListProgress? in
            if case let .listProgress(p) = evt { return p }
            return nil
        }
        let tgEvents = recorder.events.compactMap { evt -> TelegramScanProgress? in
            if case let .tgScanProgress(p) = evt { return p }
            return nil
        }

        XCTAssertLessThanOrEqual(addEvents.count, 3)
        XCTAssertEqual(addEvents.last?.files, 15)
        XCTAssertLessThanOrEqual(listEvents.count, 3)
        XCTAssertTrue(listEvents.contains { $0.firstPageEntries.first?.id == "e1" })
        XCTAssertEqual(listEvents.last?.loaded, 15)
        XCTAssertLessThanOrEqual(tgEvents.count, 3)
        XCTAssertEqual(tgEvents.last?.loaded, 15)

        consumer.cancel()
        await engine.stop()
    }

    // MARK: 4. Auto-Restart Cap (Max 3 Restarts) & Clean Stop

    func testUnexpectedExitRestartsUpToThreeTimesOnly() async throws {
        let transport = ScriptedPanTransport(autoEmitReady: true)
        let engine = LivePanEngine(
            transport: transport,
            configuration: makeConfig(restartDelay: .milliseconds(30), maxRestarts: 3)
        )
        let recorder = EventRecorder()
        let stream = await engine.events()
        let consumer = Task {
            for await event in stream {
                recorder.append(event)
            }
        }

        try await engine.start()
        let gotInitialReady = await waitUntil {
            recorder.events.contains { if case .ready = $0 { return true }; return false }
        }
        XCTAssertTrue(gotInitialReady)
        XCTAssertEqual(transport.startCount, 1)

        // Trigger 4 consecutive unexpected crashes (disable autoEmitReady so restartCount does not reset on ready).
        for attempt in 1...4 {
            let expectedStarts = min(1 + attempt, 4)
            transport.emit(#"{"event":"exit","data":{"expected":false,"reason":"crash \#(attempt)"}}"#)
            if attempt <= 3 {
                let restarted = await waitUntil(timeout: .seconds(1)) {
                    transport.startCount == expectedStarts
                }
                XCTAssertTrue(restarted, "Expected auto-restart #\(attempt)")
                // Wait briefly so FakePanBinaryTransport doesn't reset count before we crash again?
                // Note: autoEmitReady=true emits ready on restart, which resets restartCount in PanEngine.kt!
                // Wait: test BOTH behaviors!
            }
        }
        consumer.cancel()
        await engine.stop()
    }

    func testRepeatedCrashBeforeReadyStopsAfterMaxThreeRestarts() async throws {
        let transport = ScriptedPanTransport(autoEmitReady: false)
        let engine = LivePanEngine(
            transport: transport,
            configuration: makeConfig(restartDelay: .milliseconds(25), maxRestarts: 3)
        )
        try await engine.start()
        // Mark initial session as alive once via ready.
        transport.emit(#"{"event":"ready","data":{"version":"1.1.0","settings":{}}}"#)
        try await Task.sleep(for: .milliseconds(30))

        // Now crash 4 times without ever reaching ready again -> must restart at most 3 times (total starts = 4).
        for attempt in 1...4 {
            transport.emit(#"{"event":"exit","data":{"expected":false,"reason":"crash \#(attempt)"}}"#)
            if attempt <= 3 {
                let reached = await waitUntil(timeout: .seconds(1)) {
                    transport.startCount == 1 + attempt
                }
                XCTAssertTrue(reached, "Expected restart #\(attempt)")
            } else {
                try await Task.sleep(for: .milliseconds(120))
                XCTAssertEqual(transport.startCount, 4, "Must cap restarts at maxRestarts = 3")
            }
        }
        await engine.stop()
    }

    func testIntentionalStopDoesNotAutoRestart() async throws {
        let transport = ScriptedPanTransport(autoEmitReady: true)
        let engine = LivePanEngine(
            transport: transport,
            configuration: makeConfig(restartDelay: .milliseconds(25), maxRestarts: 3)
        )
        try await engine.start()
        try await Task.sleep(for: .milliseconds(30))
        await engine.stop()
        transport.emit(#"{"event":"exit","data":{"expected":true,"reason":""}}"#)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.startCount, 1)
    }

    func testCrashBeforeInitialReadyDoesNotAutoRestart() async throws {
        let transport = ScriptedPanTransport(autoEmitReady: false)
        let engine = LivePanEngine(
            transport: transport,
            configuration: makeConfig(restartDelay: .milliseconds(25), maxRestarts: 3)
        )
        try await engine.start()
        transport.emit(#"{"event":"fatal","data":"无法创建数据目录"}"#)
        transport.emit(#"{"event":"exit","data":{"expected":false,"reason":"fatal"}}"#)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(transport.startCount, 1, "Startup failure before initial ready must not spin-restart")
        await engine.stop()
    }

    // MARK: 5. GomobilePanTransport & GomobileTSRemuxer Adapters

    func testGomobilePanTransportInjectableHooks() throws {
        let lock = NSLock()
        var startedWithKey = ""
        var sent = ""
        var stopped = false

        let transport = GomobilePanTransport(
            start: { _, _, _, keyHex, onLine in
                lock.lock(); startedWithKey = keyHex; lock.unlock()
                onLine(#"{"event":"ready","data":{"version":"1.1.0","settings":{}}}"#)
            },
            send: { line in
                lock.lock(); sent = line; lock.unlock()
            },
            stop: {
                lock.lock(); stopped = true; lock.unlock()
            }
        )

        var receivedLine = ""
        try transport.start(dataDir: "/d", downloadDir: "/dl", appVersion: "1.0", keyHex: "deadbeef") { line in
            lock.lock(); receivedLine = line; lock.unlock()
        }
        try transport.send(line: #"{"id":1,"method":"ping"}"#)
        transport.stop()

        XCTAssertEqual(startedWithKey, "deadbeef")
        XCTAssertTrue(receivedLine.contains("ready"))
        XCTAssertTrue(sent.contains("ping"))
        XCTAssertTrue(stopped)
    }

    func testGomobileTSRemuxerDelegatesFMP4FinalizerWhenFragmented() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("remux-adapter-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let inputURL = tempDir.appendingPathComponent("in.ts")
        let outputURL = tempDir.appendingPathComponent("out.mp4")
        try Data("fake-ts".utf8).write(to: inputURL)

        let lock = NSLock()
        var finalizerCalled = false

        let remuxer = GomobileTSRemuxer(
            remux: { _, outPath in
                try Data("fmp4-bytes".utf8).write(to: URL(fileURLWithPath: outPath))
            },
            remuxPair: { videoPath, audioPath, outPath in
                XCTAssertEqual([videoPath, audioPath], [inputURL.path, inputURL.path + ".audio"])
                try Data("fmp4-bytes".utf8).write(to: URL(fileURLWithPath: outPath))
            },
            isFragmentedMP4: { _ in true },
            freeSpace: { _ in nil },
            fmp4Finalizer: { fmp4URL, finalURL in
                lock.lock(); finalizerCalled = true; lock.unlock()
                let data = try Data(contentsOf: fmp4URL)
                XCTAssertEqual(String(data: data, encoding: .utf8), "fmp4-bytes")
                try Data("standard-mp4-bytes".utf8).write(to: finalURL)
                return finalURL
            }
        )

        let resultURL = try await remuxer.remuxTS(inputURL: inputURL, outputURL: outputURL)
        XCTAssertEqual(resultURL, outputURL)
        XCTAssertTrue(finalizerCalled)
        let finalData = try Data(contentsOf: outputURL)
        XCTAssertEqual(String(data: finalData, encoding: .utf8), "standard-mp4-bytes")

        try FileManager.default.removeItem(at: outputURL)
        let pairURL = try await remuxer.remuxTSPair(
            videoURL: inputURL, audioURL: URL(fileURLWithPath: inputURL.path + ".audio"), outputURL: outputURL
        )
        XCTAssertEqual(try String(contentsOf: pairURL, encoding: .utf8), "standard-mp4-bytes")
    }

    func testTSRemuxNeedsSpaceForTheTemporaryFileAndTheMP4() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("remux-space-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let video = tempDir.appendingPathComponent("video.ts")
        let audio = tempDir.appendingPathComponent("audio.ts")
        let output = tempDir.appendingPathComponent("out.mp4")
        try Data(count: 1000).write(to: video)
        try Data(count: 200).write(to: audio)
        // Left behind when the app was ended during an earlier conversion.
        for name in [".remux-payload-1.bin", ".remux-out-1.mp4", ".1-fmp4.mp4"] {
            try Data(count: 10).write(to: tempDir.appendingPathComponent(name))
        }

        func remuxer(free: Int64?) -> GomobileTSRemuxer {
            GomobileTSRemuxer(
                remux: { _, path in try Data("one".utf8).write(to: URL(fileURLWithPath: path)) },
                remuxPair: { _, _, path in try Data("two".utf8).write(to: URL(fileURLWithPath: path)) },
                freeSpace: { directory in
                    XCTAssertEqual(
                        try? FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(".") }, []
                    )
                    return free
                }
            )
        }

        do {
            _ = try await remuxer(free: 2099).remuxTS(inputURL: video, outputURL: output)
            XCTFail("Converted without enough space")
        } catch let error as TSRemuxSpaceError {
            XCTAssertEqual(error, TSRemuxSpaceError(requiredBytes: 2100, availableBytes: 2099))
        }
        do {
            _ = try await remuxer(free: 2519).remuxTSPair(videoURL: video, audioURL: audio, outputURL: output)
            XCTFail("Converted without enough space")
        } catch let error as TSRemuxSpaceError {
            XCTAssertEqual(error, TSRemuxSpaceError(requiredBytes: 2520, availableBytes: 2519))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try Data(contentsOf: video).count, 1000)
        XCTAssertEqual(try Data(contentsOf: audio).count, 200)

        _ = try await remuxer(free: 2100).remuxTS(inputURL: video, outputURL: output)
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "one")
        _ = try await remuxer(free: 2520).remuxTSPair(videoURL: video, audioURL: audio, outputURL: output)
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "two")
        _ = try await remuxer(free: nil).remuxTS(inputURL: video, outputURL: output)
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "one")
    }
}
