import Foundation
import XCTest
@testable import CoreKit

private actor StubPythonRuntime: PythonRuntime {
    private var responses: [String: String]
    private var onCall: (@Sendable (_ fn: String, _ argsJSON: String) async -> Void)?

    init(
        responses: [String: String] = [:],
        onCall: (@Sendable (_ fn: String, _ argsJSON: String) async -> Void)? = nil
    ) {
        self.responses = responses
        self.onCall = onCall
    }

    func start() async throws {}

    func preload() async throws -> RuntimeDiagnostics {
        await diagnostics()
    }

    func call(function: String, argsJSON: String) async throws -> String {
        if let onCall {
            await onCall(function, argsJSON)
        }
        guard let raw = responses[function] else {
            throw PythonBridgeError.unknownFunction(function)
        }
        return raw
    }

    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(
            pythonVersion: "3.13.3",
            ytdlpVersion: "2026.12.12",
            extractorCount: 1700,
            preloadDurationMs: 250,
            isReady: true
        )
    }
}

final class PythonServicesTests: XCTestCase {
    func testParseOwnersReleaseEachDiscardedVideoAndPlaylistOnce() async throws {
        let released = expectation(description: "all parse results released")
        released.expectedFulfillmentCount = 3
        let runtime = StubPythonRuntime(responses: [
            "parse": #"{"ok":true,"data":{"videos":[{"key":"one"},{"key":"two"}],"playlist":{"key":"list"}}}"#
        ], onCall: { function, _ in
            if function == "release_result" { released.fulfill() }
        })
        let service = PythonParseService(runtime: runtime)
        func discard() async throws {
            let outcome = try await service.parseOutcome(url: "https://example.invalid", probeCollection: true,
                                                        cardID: "card", onNote: { _ in true })
            guard case let .videosAndPlaylist(videos, sheet) = outcome else { return XCTFail() }
            let copy = sheet.switchingSource(to: "other", entries: [])
            XCTAssertTrue(copy.parseOwner === sheet.parseOwner)
            let encoded = try JSONEncoder().encode(videos)
            XCTAssertEqual(try JSONDecoder().decode([ParsedMedia].self, from: encoded), videos)
            XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("parseOwner"))
        }
        try await discard()
        await fulfillment(of: [released], timeout: 2)
    }

    func testParseServiceDecodesVideoGalleryCollectionAndError() async throws {
        let host = HostServicesImpl(keychainStore: KeychainStore.inMemory())
        let singleVideoEnvelope = """
        {
          "ok": true,
          "data": {
            "key": "BiliBili:BV1GJ411x7h7",
            "url": "https://www.bilibili.com/video/BV1GJ411x7h7",
            "title": "测试视频标题",
            "platform": "B站",
            "uploader": "测试 UP 主",
            "duration": 212.5,
            "thumbnail": "https://i0.hdslb.com/cover.jpg",
            "locked": "4K 需大会员",
            "subs": ["中文", "English (自动)"],
            "danmaku": true,
            "comment_count": 321,
            "history": [{"quality": "1080P", "uri": "photos://id-1", "ts": 1734000000}],
            "collection": {"kind": "分P", "title": "系列合集", "current": 0, "count": 5, "pos": "1/5"},
            "gallery": "2 张图片",
            "images": [
              [1, "https://img/1_thumb.jpg", true, "https://img/1.jpg"],
              [2, "https://img/2_thumb.jpg", false, "https://img/2.jpg"]
            ],
            "options": [
              {"label": "1080P · H.264 · 40 MB", "tag": "1080P", "kind": "video", "size": 41943040, "res": 1080, "streams": 2, "save": ""},
              {"label": "仅音频 · M4A · 4 MB", "tag": "音频", "kind": "audio", "size": 4194304, "res": 0, "streams": 1, "save": ""}
            ]
          }
        }
        """

        let runtime = StubPythonRuntime(
            responses: [
                PythonBridgeFunction.unwrapLinks: "{\"ok\":true,\"data\":{\"text\":\"https://www.bilibili.com/video/BV1GJ411x7h7\"}}",
                PythonBridgeFunction.extractURLs: "{\"ok\":true,\"data\":{\"urls\":[\"https://www.bilibili.com/video/BV1GJ411x7h7\"]}}",
                PythonBridgeFunction.noLinkReason: "{\"ok\":true,\"data\":{\"reason\":\"不支持 ed2k 链接\"}}",
                PythonBridgeFunction.needsQueue: "{\"ok\":true,\"data\":{\"needs_queue\":false}}",
                PythonBridgeFunction.parse: singleVideoEnvelope
            ],
            onCall: { fn, _ in
                if fn == PythonBridgeFunction.parse {
                    _ = await host.handleParseNote(cardID: "c1", text: "正在重试")
                }
            }
        )

        let service = PythonParseService(runtime: runtime, hostServices: host)

        let unwrapped = await service.unwrapLinks(in: "raw")
        XCTAssertEqual(unwrapped, "https://www.bilibili.com/video/BV1GJ411x7h7")
        let urls = await service.extractURLs(from: unwrapped)
        XCTAssertEqual(urls, ["https://www.bilibili.com/video/BV1GJ411x7h7"])
        let reason = await service.noLinkReason(for: "ed2k://foo")
        XCTAssertEqual(reason, "不支持 ed2k 链接")

        let noteBox = NSLock()
        var notes: [String] = []
        let outcome = try await service.parseOutcome(
            url: urls[0],
            probeCollection: true,
            cardID: "c1",
            onNote: { text in
                noteBox.lock()
                notes.append(text)
                noteBox.unlock()
                return true
            }
        )

        noteBox.lock()
        XCTAssertEqual(notes, ["正在重试"])
        noteBox.unlock()

        guard case .video(let media) = outcome else {
            return XCTFail("Expected .video outcome")
        }
        XCTAssertEqual(media.key, "BiliBili:BV1GJ411x7h7")
        XCTAssertEqual(media.platform, "B站")
        XCTAssertEqual(media.options.count, 2)
        XCTAssertEqual(media.options[0].container, "mp4")
        XCTAssertEqual(media.options[1].container, "m4a")
        XCTAssertEqual(media.galleryImages.count, 2)
        XCTAssertTrue(media.galleryImages[0].isLivePhoto)
        XCTAssertEqual(media.collection?.positionLabel, "1/5")
        XCTAssertEqual(media.historyHits.first?.uri, "photos://id-1")

        // Verify ParseErrorInfo mapping
        let errorRuntime = StubPythonRuntime(responses: [
            PythonBridgeFunction.needsQueue: "{\"ok\":true,\"data\":{\"needs_queue\":false}}",
            PythonBridgeFunction.parse: """
            {
              "ok": true,
              "data": {
                "error": "需要登录 YouTube",
                "body": "请在设置里导入 cookies.txt",
                "act": "import",
                "site": "youtube.com",
                "dead": false,
                "help": "YouTube 提示人机验证",
                "outdated": true,
                "latest_error": "已是最新内核",
                "raw": "Sign in to confirm you're not a bot",
                "log": "warning line"
              }
            }
            """
        ])
        let errorService = PythonParseService(runtime: errorRuntime)
        do {
            _ = try await errorService.parse(url: "https://youtu.be/abc")
            XCTFail("Expected ParseErrorInfo")
        } catch let err as ParseErrorInfo {
            XCTAssertEqual(err.title, "需要登录 YouTube")
            XCTAssertEqual(err.action, .importCookies)
            XCTAssertEqual(err.site, "youtube.com")
            XCTAssertTrue(err.isOutdated)
            XCTAssertFalse(err.isDead)
            XCTAssertTrue(err.rawLog.contains("not a bot"))
        }
    }

    func testAuthCoreUpdateAndHelpServicesDecodeResponses() async throws {
        let host = HostServicesImpl(keychainStore: KeychainStore.inMemory())
        let runtime = StubPythonRuntime(
            responses: [
                PythonBridgeFunction.biliStatus: "{\"ok\":true,\"data\":{\"logged_in\":true,\"name\":\"Maple\",\"vip\":true,\"vip_label\":\"年度大会员\"}}",
                PythonBridgeFunction.qrPoll: "{\"ok\":true,\"data\":{\"status\":\"success\",\"msg\":\"登录成功\",\"logged_in\":true,\"name\":\"Maple\",\"vip\":true,\"vip_label\":\"年度大会员\"}}",
                PythonBridgeFunction.cookiesStatus: "{\"ok\":true,\"data\":{\"sites\":[{\"site\":\"youtube.com\",\"name\":\"YouTube\",\"count\":14,\"age_days\":3,\"expires\":1900000000}]}}",
                PythonBridgeFunction.loginsCheck: "{\"ok\":true,\"data\":{\"youtube.com\":{\"state\":\"ok\",\"text\":\"登录有效\"}}}",
                PythonBridgeFunction.coreInfo: "{\"ok\":true,\"data\":{\"version\":\"2026.12.12\",\"bundled\":\"2026.12.12\",\"downloaded\":\"\",\"active\":false,\"error\":\"\"}}",
                PythonBridgeFunction.coreLatest: "{\"ok\":true,\"data\":{\"ok\":true,\"latest\":\"2026.12.20\",\"newer\":true,\"uptodate\":false}}",
                PythonBridgeFunction.coreUpdate: "{\"ok\":true,\"data\":{\"ok\":true,\"old\":\"2026.12.12\",\"new\":\"2026.12.20\",\"updated\":true,\"pending\":true}}",
                PythonBridgeFunction.appCheck: "{\"ok\":true,\"data\":{\"ok\":true,\"version\":\"2.9.0\",\"page\":\"https://github.com/KlaraGraff/link-downloader/releases/latest\",\"notes\":\"修复解析\",\"published\":\"2026-12-15\"}}",
                PythonBridgeFunction.helpJSON: """
                {
                  "ok": true,
                  "data": {
                    "qq": "1139904997",
                    "tour": [["第一步", "复制并粘贴链接"]],
                    "groups": [
                      ["最常遇到的问题", [["解析失败怎么办？", "检查网络或登录状态"]]],
                      ["用法", [["选清晰度", "点清晰度行展开列表"]]],
                      ["其它问题", [["关于隐私", "所有数据仅存本地"]]]
                    ]
                  }
                }
                """
            ],
            onCall: { fn, _ in
                if fn == PythonBridgeFunction.coreUpdate {
                    await host.handleCoreUpdateProgress(0.5)
                    await host.handleCoreUpdateProgress(1.0)
                }
            }
        )

        let auth = PythonAuthService(runtime: runtime)
        let bili = await auth.biliStatus()
        XCTAssertTrue(bili.loggedIn)
        XCTAssertEqual(bili.name, "Maple")
        XCTAssertTrue(bili.isVIP)

        let poll = await auth.pollBiliQR()
        XCTAssertEqual(poll.state, .success)
        XCTAssertEqual(poll.account?.name, "Maple")

        let sites = await auth.cookieSites()
        XCTAssertEqual(sites.count, 1)
        XCTAssertEqual(sites[0].displayName, "YouTube")

        let checks = await auth.checkAllLogins(force: true)
        XCTAssertEqual(checks["youtube.com"]?.state, .ok)

        let coreUpdate = PythonCoreUpdateService(runtime: runtime, hostServices: host)
        let info = await coreUpdate.info()
        XCTAssertEqual(info.currentVersion, "2026.12.12")
        let latest = try await coreUpdate.checkLatest(channel: .stable)
        XCTAssertTrue(latest.hasUpdate)

        let progLock = NSLock()
        var fractions: [Double] = []
        let updateRes = try await coreUpdate.installUpdate(channel: .stable) { frac in
            progLock.lock()
            fractions.append(frac)
            progLock.unlock()
        }
        XCTAssertTrue(updateRes.updated)
        XCTAssertTrue(updateRes.pendingRestart)
        progLock.lock()
        XCTAssertEqual(fractions, [0.5, 1.0])
        progLock.unlock()

        let appRel = try await coreUpdate.checkAppUpdate(currentVersion: "2.8.1")
        XCTAssertTrue(appRel.hasNewVersion)
        XCTAssertEqual(appRel.version, "2.9.0")

        let help = PythonHelpService(runtime: runtime)
        let guide = try await help.loadHelpGuide()
        XCTAssertEqual(guide.tour.count, 1)
        XCTAssertEqual(guide.usage.count, 1)
        XCTAssertEqual(guide.faq.count, 2)
        XCTAssertEqual(guide.faq.first?.title, "解析失败怎么办？")
    }

    func testCoreUpdateServiceDistributionFlagGatesOnlineUpdateWhileKeepingBundledInfo() async throws {
        let calledBox = NSLock()
        var calledFunctions: [String] = []

        let runtime = StubPythonRuntime(
            responses: [
                PythonBridgeFunction.coreInfo: "{\"ok\":true,\"data\":{\"version\":\"2026.12.20\",\"bundled\":\"2026.12.12\",\"downloaded\":\"2026.12.20\",\"active\":true,\"error\":\"\"}}",
                PythonBridgeFunction.coreLatest: "{\"ok\":true,\"data\":{\"ok\":true,\"latest\":\"2026.12.25\",\"newer\":true,\"uptodate\":false}}",
                PythonBridgeFunction.coreUpdate: "{\"ok\":true,\"data\":{\"ok\":true,\"old\":\"2026.12.12\",\"new\":\"2026.12.25\",\"updated\":true,\"pending\":true}}",
                PythonBridgeFunction.coreReset: "{\"ok\":true,\"data\":{\"ok\":true}}"
            ],
            onCall: { fn, _ in
                calledBox.lock()
                calledFunctions.append(fn)
                calledBox.unlock()
            }
        )

        // TestFlight mode (App Review 2.5.2): online core update disabled, bundled version still reported.
        let testflightService = PythonCoreUpdateService(
            runtime: runtime,
            allowsOnlineCoreUpdate: DistributionVariant.testflight.allowsOnlineCoreUpdate
        )
        XCTAssertFalse(testflightService.allowsOnlineCoreUpdate)

        let tfInfo = await testflightService.info()
        XCTAssertEqual(tfInfo.bundledVersion, "2026.12.12")
        XCTAssertEqual(tfInfo.currentVersion, "2026.12.12")
        XCTAssertEqual(tfInfo.downloadedVersion, "")
        XCTAssertFalse(tfInfo.isOverrideActive)

        do {
            _ = try await testflightService.checkLatest(channel: .stable)
            XCTFail("Expected checkLatest to fail when online core update is disabled")
        } catch let PythonBridgeError.remoteError(code, _) {
            XCTAssertEqual(code, PythonCoreUpdateService.onlineUpdateDisabledCode)
        }

        do {
            _ = try await testflightService.installUpdate(channel: .stable) { _ in }
            XCTFail("Expected installUpdate to fail when online core update is disabled")
        } catch let PythonBridgeError.remoteError(code, _) {
            XCTAssertEqual(code, PythonCoreUpdateService.onlineUpdateDisabledCode)
        }

        do {
            try await testflightService.resetOverride()
            XCTFail("Expected resetOverride to fail when online core update is disabled")
        } catch let PythonBridgeError.remoteError(code, _) {
            XCTAssertEqual(code, PythonCoreUpdateService.onlineUpdateDisabledCode)
        }

        calledBox.lock()
        let tfCalled = calledFunctions
        calledFunctions.removeAll()
        calledBox.unlock()
        // Only core_info should have reached Python; never core_latest / core_update / core_reset.
        XCTAssertEqual(tfCalled, [PythonBridgeFunction.coreInfo])

        // Sideload mode: unchanged behaviour (online core update allowed).
        let sideloadService = PythonCoreUpdateService(
            runtime: runtime,
            allowsOnlineCoreUpdate: DistributionVariant.sideload.allowsOnlineCoreUpdate
        )
        XCTAssertTrue(sideloadService.allowsOnlineCoreUpdate)

        let slInfo = await sideloadService.info()
        XCTAssertEqual(slInfo.currentVersion, "2026.12.20")
        XCTAssertTrue(slInfo.isOverrideActive)
        let latest = try await sideloadService.checkLatest(channel: .stable)
        XCTAssertTrue(latest.hasUpdate)
        let updated = try await sideloadService.installUpdate(channel: .stable) { _ in }
        XCTAssertTrue(updated.updated)
        try await sideloadService.resetOverride()

        calledBox.lock()
        let slCalled = calledFunctions
        calledBox.unlock()
        XCTAssertEqual(slCalled, [
            PythonBridgeFunction.coreInfo,
            PythonBridgeFunction.coreLatest,
            PythonBridgeFunction.coreUpdate,
            PythonBridgeFunction.coreReset
        ])
    }

    func testPartialCommentExportIsNotReportedAsComplete() async throws {
        func export(_ stopped: String) async throws -> CommentFetchResult {
            let runtime = StubPythonRuntime(responses: [
                PythonBridgeFunction.commentsFetch: #"{"ok":true,"data":{"ok":true,"n_main":60,"stopped":"\#(stopped)","notes":["有 3 张图片没有下到"]}}"#
            ], onCall: { _, _ in })
            return try await PythonParseService(runtime: runtime).fetchComments(
                url: "https://www.bilibili.com/video/BV1", options: CommentFetchOptions(),
                outputRoot: FileManager.default.temporaryDirectory, jobID: "j", onProgress: { _ in }
            )
        }
        let partial = try await export("B站暂时限制了访问")
        XCTAssertTrue(partial.stoppedEarly)
        XCTAssertEqual(partial.notes, ["没有抓完：B站暂时限制了访问", "有 3 张图片没有下到"])
        let complete = try await export("")
        XCTAssertFalse(complete.stoppedEarly)
    }

    func testHostServicesThrottlesCoreUpdateAndCommentProgressAt4HzWhilePassingStageChangesImmediately() async throws {
        let host = HostServicesImpl(
            keychainStore: KeychainStore.inMemory(),
            progressThrottleInterval: .milliseconds(120)
        )

        let lock = NSLock()
        var coreFractions: [Double] = []
        var commentUpdates: [CommentProgress] = []

        host.registerCoreUpdateProgressHandler { fraction in
            lock.lock()
            coreFractions.append(fraction)
            lock.unlock()
        }
        host.registerCommentProgressHandler(jobID: "job-1") { progress in
            lock.lock()
            commentUpdates.append(progress)
            lock.unlock()
        }
        defer {
            host.clearCoreUpdateProgressHandler()
            host.unregisterCommentProgressHandler(jobID: "job-1")
        }

        let callback = host.makePyHostCallback()

        // Burst 20 core update fractions within ~5 ms: leading + trailing should collapse to <= 3 updates.
        for i in 1...19 {
            let f = Double(i) / 20.0
            _ = callback(HostCallbackKind.progressCoreUpdate, #"{"fraction":\#(f)}"#)
        }
        // Burst 15 same-stage comment updates, then a stage transition (which must flush immediately).
        for i in 1...15 {
            _ = callback(
                HostCallbackKind.progressComments,
                #"{"job_id":"job-1","stage":"抓取主评论","fetched_main":\#(i),"fetched_sub":0,"fetched_pictures":0}"#
            )
        }
        _ = callback(
            HostCallbackKind.progressComments,
            #"{"job_id":"job-1","stage":"抓取楼中楼","fetched_main":15,"fetched_sub":5,"fetched_pictures":0}"#
        )
        for i in 6...12 {
            _ = callback(
                HostCallbackKind.progressComments,
                #"{"job_id":"job-1","stage":"抓取楼中楼","fetched_main":15,"fetched_sub":\#(i),"fetched_pictures":0}"#
            )
        }

        // Wait past the 120 ms throttle window so trailing values flush.
        try await Task.sleep(for: .milliseconds(220))

        // Terminal 1.0 must pass immediately.
        _ = callback(HostCallbackKind.progressCoreUpdate, #"{"fraction":1.0}"#)

        lock.lock()
        let capturedCore = coreFractions
        let capturedComments = commentUpdates
        lock.unlock()

        XCTAssertLessThanOrEqual(capturedCore.count, 4, "Rapid core update progress ticks must be throttled")
        XCTAssertEqual(capturedCore.first ?? -1, 0.05, accuracy: 0.001)
        XCTAssertEqual(capturedCore.last ?? -1, 1.0, accuracy: 0.001)

        XCTAssertLessThanOrEqual(capturedComments.count, 5, "Rapid same-stage comment updates must be throttled")
        XCTAssertTrue(capturedComments.contains { $0.stage == "抓取主评论" })
        XCTAssertTrue(capturedComments.contains { $0.stage == "抓取楼中楼" && $0.fetchedSub == 5 })
        XCTAssertEqual(capturedComments.last?.fetchedSub, 12)
    }

    func testCheckAppUpdateDecodesSectionsAndPassesBuildVersion() async throws {
        final class ArgsRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []
            func append(_ value: String) {
                lock.withLock { values.append(value) }
            }
            func snapshot() -> [String] {
                lock.withLock { values }
            }
        }

        let recorder = ArgsRecorder()
        let runtime = StubPythonRuntime(
            responses: [
                PythonBridgeFunction.appCheck: """
                {"ok":true,"data":{"ok":true,"version":"2.8.1-apple.5","page":"https://github.com/KlaraGraff/link-downloader/releases/tag/v2.8.1-apple.5","notes":"raw fallback","sections":[{"title":"新功能","items":["合并发布","  ","iOS 专属更新"]},{"title":"空分组","items":["   "]},{"title":"修复","items":["修复状态提示"]}],"published":"2026-12-16T08:15:00Z"}}
                """
            ],
            onCall: { fn, args in
                guard fn == PythonBridgeFunction.appCheck else { return }
                recorder.append(args)
            }
        )

        let service = PythonCoreUpdateService(runtime: runtime)
        let release = try await service.checkAppUpdate(currentVersion: "2.8.1", buildVersion: "4")

        XCTAssertEqual(release.version, "2.8.1-apple.5")
        XCTAssertEqual(
            release.pageURL,
            URL(string: "https://github.com/KlaraGraff/link-downloader/releases/tag/v2.8.1-apple.5")
        )
        XCTAssertEqual(release.sections, [
            AppReleaseNoteSection(title: "新功能", items: ["合并发布", "iOS 专属更新"]),
            AppReleaseNoteSection(title: "修复", items: ["修复状态提示"])
        ])

        // Also verify nil/blank build omits "build" key so Python falls back to apple/version.json.
        _ = try await service.checkAppUpdate(currentVersion: "2.8.1", buildVersion: nil)
        _ = try await service.checkAppUpdate(currentVersion: "2.8.1", buildVersion: "   ")

        let argsCopy = recorder.snapshot()

        XCTAssertEqual(argsCopy.count, 3)
        let firstPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(argsCopy[0].utf8)) as? [String: Any]
        )
        XCTAssertEqual(firstPayload["current"] as? String, "2.8.1")
        XCTAssertEqual(firstPayload["build"] as? String, "4")

        let secondPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(argsCopy[1].utf8)) as? [String: Any]
        )
        XCTAssertEqual(secondPayload["current"] as? String, "2.8.1")
        XCTAssertNil(secondPayload["build"])

        let thirdPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(argsCopy[2].utf8)) as? [String: Any]
        )
        XCTAssertEqual(thirdPayload["current"] as? String, "2.8.1")
        XCTAssertNil(thirdPayload["build"])
    }

    func testAppVersionFormatterAndReleaseDateFormatting() throws {
        XCTAssertEqual(AppVersionFormatter.displayVersion(shortVersion: "2.9.3", buildVersion: "7"), "v2.9.3 (7)")
        XCTAssertEqual(AppVersionFormatter.displayVersion(shortVersion: "2.9.3-apple.1", buildVersion: "7"), "v2.9.3-apple.1")
        XCTAssertEqual(AppVersionFormatter.canonicalVersion(shortVersion: "2.8.1", buildVersion: "4"), "2.8.1 (4)")
        XCTAssertEqual(AppVersionFormatter.displayVersion(shortVersion: "2.8.1", buildVersion: "4"), "v2.8.1 (4)")
        XCTAssertEqual(AppVersionFormatter.displayVersion(shortVersion: "v2.8.1", buildVersion: "4"), "v2.8.1 (4)")
        XCTAssertEqual(AppVersionFormatter.displayVersion(shortVersion: "2.8.1-apple.4", buildVersion: "4"), "v2.8.1-apple.4")
        XCTAssertEqual(AppVersionFormatter.displayVersion(shortVersion: "2.8.1", buildVersion: nil), "v2.8.1")
        XCTAssertEqual(AppVersionFormatter.displayVersion(shortVersion: "2.8.1", buildVersion: ""), "v2.8.1")
        XCTAssertEqual(AppVersionFormatter.displayVersion("2.8.1-apple.5"), "v2.8.1-apple.5")
        XCTAssertEqual(AppVersionFormatter.displayVersion("v2.8.1-apple.5"), "v2.8.1-apple.5")

        XCTAssertEqual(
            AppReleaseInfo.defaultReleasesURL.absoluteString,
            "https://github.com/KlaraGraff/link-downloader/releases/latest"
        )

        let utc = TimeZone(secondsFromGMT: 0)!
        let isoRelease = AppReleaseInfo(version: "2.8.1-apple.5", publishedAt: "2026-12-16T08:15:00Z")
        let enFormatted = try XCTUnwrap(isoRelease.formattedPublishedDate(locale: Locale(identifier: "en_US"), timeZone: utc))
        XCTAssertTrue(enFormatted.contains("2026"), "Expected year in formatted date: \(enFormatted)")
        XCTAssertTrue(enFormatted.contains("16"), "Expected day in formatted date: \(enFormatted)")
        XCTAssertFalse(enFormatted.contains("T08:15"), "ISO timestamp must be formatted cleanly: \(enFormatted)")

        let zhFormatted = try XCTUnwrap(isoRelease.formattedPublishedDate(locale: Locale(identifier: "zh_Hans_CN"), timeZone: utc))
        XCTAssertTrue(zhFormatted.contains("2026"), "Expected year in zh-Hans formatted date: \(zhFormatted)")
        XCTAssertTrue(zhFormatted.contains("12") && zhFormatted.contains("16"), "Expected month/day in zh-Hans date: \(zhFormatted)")

        let fractionalRelease = AppReleaseInfo(version: "2.8.1-apple.5", publishedAt: "2026-12-16T08:15:00.500Z")
        XCTAssertNotNil(fractionalRelease.publishedDate)

        let dateOnlyRelease = AppReleaseInfo(version: "2.8.1-apple.5", publishedAt: "2026-12-15")
        let dateOnlyFormatted = try XCTUnwrap(
            dateOnlyRelease.formattedPublishedDate(locale: Locale(identifier: "en_US"), timeZone: TimeZone(secondsFromGMT: -5 * 3600)!)
        )
        XCTAssertTrue(dateOnlyFormatted.contains("15"), "Date-only string must not shift days across timezones: \(dateOnlyFormatted)")

        let emptyDateRelease = AppReleaseInfo(version: "2.8.1-apple.5", publishedAt: "   ")
        XCTAssertNil(emptyDateRelease.formattedPublishedDate())

        let legacyJSON = #"{"version":"2.8.1-apple.5","notes":"fallback notes","publishedAt":"2026-12-16"}"#
        let decodedLegacy = try JSONDecoder().decode(AppReleaseInfo.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.sections, [])
        XCTAssertEqual(decodedLegacy.notes, "fallback notes")
    }
}
