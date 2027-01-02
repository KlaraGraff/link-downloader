import CoreKit
import MediaKit
import PanKit
import Photos
import UIKit
import XCTest
import os
@testable import LinkDownloader

/// Rich mock `PanEngine` for deterministic WO-06 unit testing (passwords, tree search, stage notes, captcha, Telegram 2FA).
private actor MockPanEngine: PanEngine {
    var needPasswordUntilCode: String?
    var isDown = false
    var stageNoteToReturn = PanStageNote(text: "将临时转存至你的网盘（剩余 40 GB）", warning: false, needsLogin: false)
    var listTreeCallCount = 0
    var listDirCallCount = 0
    var pendingCaptchaList: [PanCaptchaChallenge] = []
    var submittedCaptchaCodes: [(id: String, code: String)] = []
    var refreshedCaptchaIDs: [String] = []
    var cancelledCaptchaIDs: [String] = []
    var qrPollResult = PanQRPollResult(status: .confirmed, message: "登录成功")
    var qrPollFailures = 0
    var qrPolls = 0
    var loggedOutProviders: [PanProvider] = []
    var tgLoginStageAfterPoll = "done"
    var tgRequires2FA = false
    var tgStatusValue = TelegramStatus(hasAPI: false, loggedIn: false)
    var tgDialogsToReturn: [TelegramDialog] = [
        TelegramDialog(id: "chan-1", url: "https://t.me/swift_news", kind: "channel", title: "Swift 资讯频道", username: "swift_news")
    ]
    var tgOpenPostItems: [TelegramMediaItem] = []
    var tgDownloadedIDs: [String] = []

    private var accountMap: [PanProvider: PanAccount] = [
        .baidu: PanAccount(provider: .baidu, loggedIn: false, note: "扫码登录"),
        .quark: PanAccount(provider: .quark, loggedIn: true, checked: true, nickname: "夸克用户", vipLabel: "SVIP", isVIP: true),
        .cloud123: PanAccount(provider: .cloud123, loggedIn: false, note: "扫码登录"),
        .mega: PanAccount(provider: .mega, loggedIn: false, canLogin: false, note: "免登录"),
        .pikpak: PanAccount(provider: .pikpak, loggedIn: false, note: "浏览器授权")
    ]

    func start() async throws {}
    func stop() async {}
    func ping() async throws -> String { "mock" }
    func events() async -> AsyncStream<PanEngineEvent> { AsyncStream { $0.finish() } }
    func cancelRequest(_ requestID: Int64) async {}

    func detect(text: String) async -> PanDetectResult? {
        guard let first = await detectAll(text: text).first else { return nil }
        return PanDetectResult(provider: first.provider, normalizedURL: first.url, extractionCode: first.pwd.isEmpty ? nil : first.pwd, link: first)
    }

    func detectAll(text: String) async -> [PanLink] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("pan.quark.cn") {
            return [PanLink(provider: .quark, url: trimmed, id: "q1")]
        }
        if trimmed.contains("pan.baidu.com") {
            return [PanLink(provider: .baidu, url: trimmed, id: "b1")]
        }
        return []
    }

    func openShare(link: PanLink, password: String?) async throws -> PanOpenShareResult {
        if let required = needPasswordUntilCode, password != required {
            return PanOpenShareResult(
                sessionID: "",
                provider: link.provider,
                title: link.url,
                entries: [],
                needPassword: true,
                passwordLabel: "提取码",
                wrongPassword: password != nil && !(password ?? "").isEmpty
            )
        }
        return PanOpenShareResult(
            sessionID: "sess-\(link.id)",
            provider: link.provider,
            title: "测试网盘合集",
            entries: [
                PanShareEntry(id: "root-file", name: "说明.pdf", isDirectory: false, sizeBytes: 1024, relativePath: "说明.pdf"),
                PanShareEntry(id: "dir-videos", name: "高清视频", isDirectory: true, sizeBytes: -1, relativePath: "高清视频")
            ]
        )
    }

    func listShare(url: String, code: String?) async throws -> [PanShareEntry] { [] }

    func listDir(sessionID: String, dirID: String) async throws -> [PanShareEntry] {
        listDirCallCount += 1
        return [
            PanShareEntry(id: "\(dirID)-ep1", name: "Episode_01.mp4", isDirectory: false, sizeBytes: 50_000_000, relativePath: "高清视频/Episode_01.mp4"),
            PanShareEntry(id: "\(dirID)-ep2", name: "Episode_02.mp4", isDirectory: false, sizeBytes: 60_000_000, relativePath: "高清视频/Episode_02.mp4")
        ]
    }

    func listTree(sessionID: String, ids: [String]) async throws -> PanShareTree {
        listTreeCallCount += 1
        return PanShareTree(folders: ["dir-videos": [
            PanShareEntry(id: "dir-videos-ep1", name: "Episode_01.mp4", isDirectory: false, sizeBytes: 50_000_000, relativePath: "高清视频/Episode_01.mp4"),
            PanShareEntry(id: "dir-videos-special", name: "Special_Bonus.mkv", isDirectory: false, sizeBytes: 80_000_000, relativePath: "高清视频/Special_Bonus.mkv")
        ]])
    }

    func addShareTasks(sessionID: String, entries: [PanShareEntry], saveDir: String) async throws -> PanAddTasksResult {
        let tasks = entries.map { entry in
            PanTask(id: "task-\(entry.id)", provider: .quark, name: entry.name, status: .queued, downloadedBytes: 0, totalBytes: entry.sizeBytes)
        }
        return PanAddTasksResult(added: tasks)
    }

    func closeShare(sessionID: String) async {}
    func downloadNote(sessionID: String) async throws -> String { "" }

    func stageNote(sessionID: String, sizes: [Int64], folders: Int) async throws -> PanStageNote {
        stageNoteToReturn
    }

    func accounts() async throws -> [PanAccount] {
        [PanProvider.baidu, .quark, .cloud123, .mega, .pikpak].compactMap { accountMap[$0] }
    }

    func startQRLogin(provider: PanProvider) async throws -> PanQRLogin {
        PanQRLogin(
            id: "qr-\(provider.rawValue)",
            imageDataURI: "",
            hint: "扫码登录 \(provider.displayName)",
            browserLink: provider == .pikpak ? "https://mypikpak.com/auth" : nil
        )
    }

    func pollQRLogin(provider: PanProvider, qrID: String) async throws -> PanQRPollResult {
        qrPolls += 1
        if qrPollFailures > 0 {
            qrPollFailures -= 1
            throw PanEngineError.timeout
        }
        if qrPollResult.status == .confirmed {
            accountMap[provider] = PanAccount(provider: provider, loggedIn: true, checked: true, nickname: "扫码用户")
        }
        return qrPollResult
    }

    func loginWithToken(provider: PanProvider, token: String) async throws -> PanAccount {
        let acc = PanAccount(provider: provider, loggedIn: true, checked: true, nickname: "PikPak授权用户")
        accountMap[provider] = acc
        return acc
    }

    func refreshAccount(provider: PanProvider, force: Bool) async throws -> PanAccount {
        accountMap[provider] ?? PanAccount(provider: provider)
    }

    func logout(provider: PanProvider) async throws {
        loggedOutProviders.append(provider)
        accountMap[provider] = PanAccount(provider: provider, loggedIn: false)
    }

    func pendingCaptchas() async throws -> [PanCaptchaChallenge] { pendingCaptchaList }

    func submitCaptcha(id: String, code: String) async throws {
        submittedCaptchaCodes.append((id, code))
        pendingCaptchaList.removeAll { $0.id == id }
    }

    func cancelCaptcha(id: String) async throws {
        cancelledCaptchaIDs.append(id)
        pendingCaptchaList.removeAll { $0.id == id }
    }

    func refreshCaptcha(id: String) async throws {
        refreshedCaptchaIDs.append(id)
    }

    func listTasks() async throws -> [PanTask] {
        if isDown { throw PanEngineError.notRunning }
        return [PanTask(id: "p", provider: .quark, name: "p", status: .paused, downloadedBytes: 1, totalBytes: 10)]
    }
    func pause(taskID: String) async throws {}
    func resume(taskID: String) async throws {}
    func pauseMany(taskIDs: [String]) async throws {}
    func resumeMany(taskIDs: [String]) async throws {}
    func removeMany(taskIDs: [String], deleteFile: Bool) async throws {}
    func pauseForSystem() async throws -> [String] { [] }
    func resumeSystemPaused() async throws {}
    func pauseAll() async throws {}
    func resumeAll() async throws {}
    func clearCompleted() async throws {}
    func retryFailed() async throws -> Int { 0 }
    func getSettings() async throws -> PanEngineSettings { PanEngineSettings() }
    func saveSettings(_ settings: PanEngineSettings) async throws -> PanEngineSettings { settings }

    // Telegram
    func tgStatus() async throws -> TelegramStatus {
        if isDown { throw PanEngineError.notRunning }
        return tgStatusValue
    }
    func tgConfig(proxy: String) async throws {}

    func tgSetAPI(apiID: Int, apiHash: String) async throws -> TelegramStatus {
        tgStatusValue = TelegramStatus(hasAPI: apiID > 0 && !apiHash.isEmpty, customAPI: true, apiID: apiID, loggedIn: tgStatusValue.loggedIn, user: tgStatusValue.user)
        return tgStatusValue
    }

    func tgDetect(text: String) async -> [TelegramLink] {
        text.contains("t.me/") ? [TelegramLink(url: text)] : []
    }

    func tgLoginQR() async throws -> TelegramLoginState {
        TelegramLoginState(stage: "qr", qrImageDataURI: "")
    }

    func tgLoginState() async throws -> TelegramLoginState {
        if tgLoginStageAfterPoll == "done" {
            tgStatusValue = TelegramStatus(hasAPI: true, customAPI: true, apiID: tgStatusValue.apiID, loggedIn: true, user: TelegramUser(firstName: "Maple"))
        }
        return TelegramLoginState(stage: tgLoginStageAfterPoll, passwordHint: tgRequires2FA ? "常用密码" : "")
    }

    func tgSendCode(phone: String) async throws -> TelegramLoginState {
        TelegramLoginState(stage: "code", phoneHint: phone)
    }

    func tgResendCode() async throws -> TelegramLoginState {
        TelegramLoginState(stage: "code")
    }

    func tgSignIn(code: String) async throws -> TelegramStatus {
        if tgRequires2FA {
            tgStatusValue = TelegramStatus(hasAPI: true, loggedIn: false, loginStage: "password")
            tgLoginStageAfterPoll = "password"
            return tgStatusValue
        }
        tgStatusValue = TelegramStatus(hasAPI: true, loggedIn: true, user: TelegramUser(firstName: "PhoneUser"))
        return tgStatusValue
    }

    func tgPassword(_ password: String) async throws -> TelegramStatus {
        tgStatusValue = TelegramStatus(hasAPI: true, loggedIn: true, user: TelegramUser(firstName: "TwoFAUser"))
        return tgStatusValue
    }

    func tgCancelLogin() async {}

    func tgLogout() async throws {
        tgStatusValue = TelegramStatus(hasAPI: tgStatusValue.hasAPI, customAPI: tgStatusValue.customAPI, apiID: tgStatusValue.apiID, loggedIn: false)
    }

    func tgDialogs() async throws -> [TelegramDialog] { tgDialogsToReturn }

    func tgOpen(url: String) async throws -> TelegramOpenResult {
        TelegramOpenResult(
            sessionID: "tg-sess-1",
            url: url,
            title: "Swift 资讯频道",
            username: "swift_news",
            members: 15400,
            counts: ["video": 2, "audio": 1],
            postItems: tgOpenPostItems
        )
    }

    func tgScan(sessionID: String, kind: TelegramMediaKind, limit: Int) async throws -> TelegramScanResult {
        let items: [TelegramMediaItem]
        switch kind {
        case .video:
            items = [
                TelegramMediaItem(id: "vid-1", messageID: 101, kind: .video, name: "wwdc_keynote.mp4", title: "WWDC 主题演讲", caption: "SwiftUI 更新", sizeBytes: 20_000_000, durationSeconds: 320, width: 1920, height: 1080),
                TelegramMediaItem(id: "vid-2", messageID: 102, kind: .video, name: "metal_demo.mp4", title: "Metal 渲染示例", caption: "着色器优化", sizeBytes: 10_000_000, durationSeconds: 95, width: 1280, height: 720)
            ]
        case .audio:
            items = [
                TelegramMediaItem(id: "aud-1", messageID: 201, kind: .audio, name: "podcast.m4a", title: "开发者播客", sizeBytes: 5_000_000, durationSeconds: 600)
            ]
        default:
            items = []
        }
        return TelegramScanResult(items: items, loaded: items.count, total: items.count, done: true)
    }

    func tgThumbs(sessionID: String, ids: [String]) async throws -> [String: String] { [:] }

    func tgDownload(sessionID: String, ids: [String], saveDir: String) async throws -> PanAddTasksResult {
        tgDownloadedIDs.append(contentsOf: ids)
        let added = ids.map { id in
            PanTask(id: "tg-task-\(id)", provider: .telegram, name: "\(id).mp4", status: .queued, downloadedBytes: 0, totalBytes: 1000)
        }
        return PanAddTasksResult(added: added)
    }

    func tgClose(sessionID: String) async {}

    // Test configuration helpers
    func setNeedPassword(_ code: String?) { needPasswordUntilCode = code }
    func setPendingCaptchas(_ list: [PanCaptchaChallenge]) { pendingCaptchaList = list }
    func setQRPoll(failures: Int, result: PanQRPollStatus = .confirmed) {
        (qrPolls, qrPollFailures, qrPollResult) = (0, failures, PanQRPollResult(status: result, message: ""))
    }
    func setDown(_ value: Bool) { isDown = value }
    func setTgRequires2FA(_ value: Bool) { tgRequires2FA = value }
    func setTgOpenPostItems(_ items: [TelegramMediaItem]) { tgOpenPostItems = items }
}

private struct MockHDRMuxer: Muxer {
    func merge(_ request: MuxRequest, onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL { request.outputURL }
    func remuxFragmentedMP4(inputURL: URL, outputURL: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL { outputURL }
    func isMPEGTS(at url: URL) -> Bool { false }

    func inspectMedia(at url: URL) async throws -> MediaFileInfo {
        MediaFileInfo(
            width: 3840,
            height: 2160,
            frameRate: 60,
            durationSeconds: 240,
            videoCodecFourCC: "hvc1",
            audioCodecFourCC: "mp4a",
            bitrateBitsPerSecond: 18_500_000,
            isHDR: true,
            hasDolbyVisionDVCC: true,
            isPlayable: true,
            fileSizeBytes: 520_000_000
        )
    }
}

@MainActor
final class LibraryPanTelegramTests: XCTestCase {

    // MARK: - Library Tests

    func testShareSendsTheSavedItemNotTheLink() {
        func item(_ uri: String, count: Int = 0, exists: Bool = true) -> HistoryItem {
            HistoryItem(id: 1, title: "t", platform: "B站", sourceURL: "https://example.com/v", savedURI: uri,
                        sizeBytes: 1, exists: exists, itemCount: count)
        }
        XCTAssertEqual(LibraryViewModel.shareSource(for: item("photos://a")), .photos(count: 1))
        XCTAssertEqual(LibraryViewModel.shareSource(for: item("photos://a", count: 4)), .photos(count: 4))
        XCTAssertEqual(LibraryViewModel.shareSource(for: item("file:///a.m4a")), .file(URL(fileURLWithPath: "/a.m4a")))
        XCTAssertNil(LibraryViewModel.shareSource(for: item("file:///a.m4a", exists: false)))
        XCTAssertNil(LibraryViewModel.shareSource(for: item("")))
    }

    func testExportFilenameFitsTheFileSystem() {
        XCTAssertEqual(PhotoExport.filename("标题", extension: "mp4"), "标题.mp4")
        XCTAssertEqual(PhotoExport.filename("a.mp4", extension: "mp4"), "a.mp4")
        let long = PhotoExport.filename(String(repeating: "👨‍👩‍👧‍👦", count: 80), extension: "mp4")
        XCTAssertLessThanOrEqual(long.utf8.count, 255)
        XCTAssertTrue(long.hasPrefix("👨‍👩‍👧‍👦") && long.hasSuffix(".mp4"))
    }

    func testHistoryFileOpensInPlayerOnlyWhenItCanPlay() async throws {
        let root = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "history-open")
        defer { try? FileManager.default.removeItem(at: root) }
        // One second of silence: 8 kHz, mono, 8-bit PCM.
        func le(_ value: UInt32, _ bytes: Int) -> Data { Data((0..<bytes).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
        var wav = Data("RIFF".utf8) + le(8036, 4) + Data("WAVEfmt ".utf8) + le(16, 4)
        wav += le(1, 2) + le(1, 2) + le(8000, 4) + le(8000, 4) + le(1, 2) + le(8, 2)
        wav += Data("data".utf8) + le(8000, 4) + Data(repeating: 128, count: 8000)
        for (name, data, expected) in [("a.wav", wav, true), ("broken.mp4", Data("x".utf8), false), ("a.pdf", wav, false)] {
            let url = root.appendingPathComponent(name)
            try data.write(to: url)
            let opens = await LibraryViewModel.opensInPlayer(url)
            XCTAssertEqual(opens, expected, name)
        }
    }

    func testLibraryHistoryDetailsInspectsMediaAndLoadsRows() async throws {
        let localItem = HistoryItem(
            id: 10,
            title: "4K 杜比视界样片",
            platform: "B站",
            sourceURL: "https://www.bilibili.com/video/BV1GJ411x7h7",
            savedURI: "file:///tmp/sample_dv.mp4",
            sizeBytes: 520_000_000,
            sectionID: 1,
            quality: "4K HDR"
        )
        let library = FakeLibrary(history: [localItem], sections: [
            LibrarySection(id: 1, name: "视频", iconName: "film", kind: .video, itemCount: 1, isBuiltin: true)
        ])
        let vm = LibraryViewModel(library: library, mediaSaver: FakeMediaSaver(), muxer: MockHDRMuxer())
        await vm.reload()

        try await vm.loadDetails(for: localItem)
        XCTAssertEqual(vm.selectedDetailMediaInfo?.width, 3840)
        XCTAssertEqual(vm.selectedDetailMediaInfo?.videoCodecFourCC, "hvc1")
        XCTAssertTrue(vm.selectedDetailMediaInfo?.hasDolbyVisionDVCC == true)
        XCTAssertEqual(vm.selectedDetailRows?.count, 1)
    }

    /// The app can open on the history page before the engine that reads the history runs.
    func testHistoryIsNotCalledEmptyBeforeItWasRead() async throws {
        let transport = FakePyHostTransport(customResponses: [
            PythonBridgeFunction.historyList: #"{"ok":true,"data":[{"id":1,"title":"a","filepath":"photos://a"}]}"#,
            PythonBridgeFunction.parseList: #"{"ok":true,"data":[]}"#,
            PythonBridgeFunction.parseCounts: #"{"ok":true,"data":{"all":0,"downloads":1}}"#,
            PythonBridgeFunction.historySections: #"{"ok":true,"data":[{"id":1,"name":"视频"}]}"#
        ])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = EmbeddedPythonRuntime(transport: transport, paths: .temporary(root: root), pythonHome: "/")
        let vm = LibraryViewModel(library: PythonLibraryService(runtime: runtime))

        await vm.loadIfNeeded(engineReady: false)
        XCTAssertEqual(vm.emptyPage(engineReady: false), .loading)

        // The engine could not start: a failure, not an empty history.
        await vm.loadIfNeeded(engineReady: true)
        XCTAssertFalse(vm.hasLoaded)
        XCTAssertEqual(vm.emptyPage(engineReady: true), .failed(PythonBridgeError.notStarted.localizedDescription))

        try await runtime.start()
        await vm.loadIfNeeded(engineReady: true)
        XCTAssertEqual(vm.historyItems.map(\.id), [1])
        XCTAssertEqual(vm.counts.downloads, 1)
        XCTAssertEqual(vm.sections.count, 1)
        XCTAssertNil(vm.errorMessage)
        XCTAssertNil(vm.emptyPage(engineReady: true))
        vm.mode = .parses
        XCTAssertEqual(vm.emptyPage(engineReady: true), .noRecords)
    }

    /// What could not be read is neither "no tasks" nor "signed out".
    func testUnreadTasksAndLoginAreNotShownAsEmpty() async throws {
        let engine = MockPanEngine()
        await engine.setDown(true)
        let tasks = TasksViewModel(downloadQueue: FakeDownloadQueue(), panEngine: engine)
        await tasks.reload(engineReady: false)
        XCTAssertFalse(tasks.hasLoaded)
        XCTAssertNil(tasks.panListError)
        await tasks.reload()
        XCTAssertTrue(tasks.hasLoaded)
        XCTAssertEqual(tasks.panListError, PanEngineError.notRunning.localizedDescription)

        let telegram = TelegramViewModel(panEngine: engine)
        await telegram.refreshStatus()
        XCTAssertFalse(telegram.hasStatus)
        XCTAssertNotNil(telegram.errorMessage)

        await engine.setDown(false)
        await tasks.reload()
        XCTAssertNil(tasks.panListError)
        XCTAssertEqual(tasks.rows.map(\.id), ["pan:p"])
        await telegram.refreshStatus()
        XCTAssertTrue(telegram.hasStatus)
        XCTAssertNil(telegram.errorMessage)

        // A later failure keeps the rows on screen.
        await engine.setDown(true)
        await tasks.reload()
        XCTAssertEqual(tasks.rows.map(\.id), ["pan:p"])
    }

    func testLibrarySectionEditorCreateUpdateHideAndDeleteRules() async throws {
        let builtin = LibrarySection(id: 1, name: "内置视频", iconName: "film", kind: .video, itemCount: 2, isBuiltin: true, isHidden: false)
        let custom = LibrarySection(id: 2, name: "学习资料", iconName: "folder", kind: .video, itemCount: 0, isBuiltin: false, isHidden: false)
        let library = FakeLibrary(sections: [builtin, custom])
        let vm = LibraryViewModel(library: library, mediaSaver: FakeMediaSaver(), muxer: FakeMuxer(), initialSectionID: 1)

        await vm.reload()
        XCTAssertEqual(vm.visibleSections.count, 2)

        // Built-in section can be hidden, which clears selectedSectionID if it was active
        try await vm.setSectionHidden(id: 1, hidden: true)
        XCTAssertNil(vm.selectedSectionID)
        XCTAssertEqual(vm.visibleSections.count, 1)

        // Built-in section cannot be deleted
        try await vm.deleteSection(id: 1)
        XCTAssertTrue(vm.sections.contains(where: { $0.id == 1 }))

        // Create, update, and delete custom section
        try await vm.createSection(name: "番剧", iconName: "star", kind: .video)
        let created = try XCTUnwrap(vm.sections.first(where: { $0.name == "番剧" }))
        try await vm.updateSection(id: created.id, name: "追番收藏", iconName: "heart")
        XCTAssertEqual(vm.sections.first(where: { $0.id == created.id })?.name, "追番收藏")
        XCTAssertEqual(vm.sections.first(where: { $0.id == created.id })?.iconName, "heart")

        try await vm.deleteSection(id: created.id)
        XCTAssertFalse(vm.sections.contains(where: { $0.id == created.id }))
    }

    func testLibraryHistoryAndParseRecordCRUDAndExportPreparation() async throws {
        let historyItem = HistoryItem(
            id: 1,
            title: "原始标题/含非法字符:测试",
            platform: "YouTube",
            sourceURL: "https://youtu.be/abc",
            savedURI: "file:///tmp/demo_video.mp4",
            sizeBytes: 12_345,
            sectionID: nil
        )
        let parseItem = ParseRecord(
            id: 2,
            kind: .video,
            parseKey: "yt:abc",
            title: "解析记录 A",
            platform: "YouTube",
            sourceURL: "https://youtu.be/abc",
            summaryInfo: "1080P"
        )
        let section = LibrarySection(id: 5, name: "精选", iconName: "star", kind: .video, itemCount: 0)
        let library = FakeLibrary(history: [historyItem], parseRecords: [parseItem], sections: [section])
        let vm = LibraryViewModel(library: library, mediaSaver: FakeMediaSaver(), muxer: FakeMuxer())

        await vm.reload()
        XCTAssertEqual(vm.historyItems.count, 1)
        XCTAssertEqual(vm.parseRecords.count, 1)

        // Export preparation for local file sanitizes filename & retains extension
        let prepared = try await vm.prepareExport(for: historyItem)
        XCTAssertEqual(prepared.fileURL, URL(string: "file:///tmp/demo_video.mp4"))
        XCTAssertTrue(prepared.suggestedFilename.hasSuffix(".mp4"))
        XCTAssertFalse(prepared.suggestedFilename.contains("/"))

        // Rename & move history
        try await vm.renameHistory(id: 1, title: "新下载标题")
        try await vm.moveHistory(id: 1, sectionID: 5)
        XCTAssertEqual(vm.historyItems.first?.title, "新下载标题")
        XCTAssertEqual(vm.historyItems.first?.sectionID, 5)

        // Rename & move parse record
        try await vm.renameParseRecord(id: 2, title: "新解析标题")
        try await vm.moveParseRecord(id: 2, sectionID: 5)
        XCTAssertEqual(vm.parseRecords.first?.title, "新解析标题")
        XCTAssertEqual(vm.parseRecords.first?.sectionID, 5)

        // Delete both
        vm.beginSelecting(historyItem)
        let plan = try await vm.removalPlan(for: vm.selectedItems)
        let outcome = await vm.remove(plan, originals: false)
        XCTAssertEqual(outcome?.removedCount, 1)
        XCTAssertFalse(vm.isSelecting)
        try await vm.deleteParseRecord(id: 2)
        XCTAssertTrue(vm.historyItems.isEmpty)
        XCTAssertTrue(vm.parseRecords.isEmpty)
    }

    func testHistorySelectionFollowsTheVisibleRowsAndSurvivesCancel() async throws {
        let items = (1...3).map { HistoryItem(id: Int64($0), title: "视频\($0)", platform: "X", sourceURL: "",
                                              savedURI: "photos://\($0)", sizeBytes: 1) }
        let state = HistoryRemovalState()
        let vm = LibraryViewModel(library: FakeLibrary(history: items), photoDeleter: CancellingPhotoDeleter(state: state),
                                  removal: state)
        await vm.reload()
        vm.beginSelecting(items[0])
        vm.toggleSelectAll()
        XCTAssertEqual(vm.selectedIDs, [1, 2, 3])
        vm.searchQuery = "视频2"
        await vm.reload()
        XCTAssertEqual(vm.selectedIDs, [2])

        let plan = try await vm.removalPlan(for: vm.selectedItems)
        let outcome = await vm.remove(plan, originals: true)
        XCTAssertEqual(outcome?.stopped, .cancelled)
        XCTAssertEqual(vm.selectedIDs, [2])
        XCTAssertTrue(vm.isSelecting)
        XCTAssertFalse(vm.isRemoving)
        vm.searchQuery = ""
        await vm.reload()
        XCTAssertEqual(vm.historyItems.count, 3)
    }

    func testFailedDeleteWaitsForAnotherAlertAndComesBackUntilConfirmed() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func waitUntil(_ what: String, until done: () -> Bool) async throws {
            for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(done(), what)
        }
        func shown() -> UIAlertController? { root.presentedViewController as? UIAlertController }

        let other = UIAlertController(title: "other", message: nil, preferredStyle: .alert)
        root.present(other, animated: false)
        try await waitUntil("other alert") { shown() === other && !other.isBeingPresented }

        let state = HistoryRemovalState { root.presentedViewController ?? root }
        let item = HistoryItem(id: 1, title: "视频", platform: "X", sourceURL: "", savedURI: "photos://1", sizeBytes: 1)
        let vm = LibraryViewModel(library: FakeLibrary(history: [item]), photoDeleter: CancellingPhotoDeleter(state: state),
                                  removal: state)
        let plan = try await vm.removalPlan(for: [item])
        let removed = await vm.remove(plan, originals: true)
        let env = AppEnvironment()
        env.historyRemoval = state
        env.showLaunchProblem(LaunchProblem(taskList: nil, historyLost: true))
        XCTAssertTrue(env.isLaunchProblemAlertPresented)

        let task = state.report(try XCTUnwrap(removed))
        state.report(try XCTUnwrap(removed)) // a second one is not lost
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(shown() === other)
        XCTAssertFalse(state.isAlertOnScreen)

        other.dismiss(animated: false)
        try await waitUntil("failed delete") { shown()?.title == "没有删除" && shown()?.isBeingPresented == false }
        XCTAssertFalse(env.isLaunchProblemAlertPresented) // the message after the start waits now

        let first = shown()
        first?.dismiss(animated: false) // closed by iOS, not by a button
        try await waitUntil("shown again") { shown() != nil && shown() !== first && shown()?.isBeingPresented == false }
        XCTAssertEqual(state.problems.count, 2)

        let second = shown()
        second?.dismiss(animated: false)
        state.confirm()
        try await waitUntil("second failure") { shown() != nil && shown() !== second && shown()?.isBeingPresented == false }
        state.confirm()
        XCTAssertTrue(state.problems.isEmpty)
        XCTAssertTrue(env.isLaunchProblemAlertPresented)
        await task.value
        shown()?.dismiss(animated: false)
    }

    /// The user says no to the system's question. While it is open, another page must see a delete running.
    private struct CancellingPhotoDeleter: PhotoDeleting {
        let state: HistoryRemovalState
        func requestAccess() async -> PhotoDeleteAccess { .full }
        func lookup(_ ids: [String]) async -> [String: Bool] { Dictionary(uniqueKeysWithValues: ids.map { ($0, true) }) }
        func delete(_ ids: [String]) async throws {
            let running = await state.isRunning
            XCTAssertTrue(running)
            throw PhotoDeletionCancelled()
        }
    }

    // MARK: - Pan Tests

    func testPanPasswordUnlockLazyTreeTriStateAndSearch() async throws {
        let engine = MockPanEngine()
        await engine.setNeedPassword("8888")
        let library = FakeLibrary()
        let vm = PanViewModel(panEngine: engine, library: library)

        let openedCount = await vm.submitInput("https://pan.quark.cn/s/demo123")
        XCTAssertEqual(openedCount, 1)
        let share = try XCTUnwrap(vm.shares.first)
        XCTAssertTrue(share.needPassword)

        // Wrong password
        await vm.submitPassword(shareID: share.id, password: "0000")
        XCTAssertTrue(share.needPassword)
        XCTAssertTrue(share.wrongPassword)

        // Correct password unlocks tree & loads stage note
        await vm.submitPassword(shareID: share.id, password: "8888")
        XCTAssertFalse(share.needPassword)
        XCTAssertEqual(share.rootNodes.count, 2)
        XCTAssertFalse(share.stageNote.text.isEmpty)

        // Lazy expand directory
        await vm.toggleExpand(shareID: share.id, nodeID: "dir-videos")
        let dirCount = await engine.listDirCallCount
        XCTAssertEqual(dirCount, 1)
        let visibleAfterExpand = vm.visibleNodes(for: share)
        XCTAssertEqual(visibleAfterExpand.count, 4) // root-file, dir-videos, ep1, ep2

        // Tri-state selection: uncheck one child -> parent becomes .mixed
        await vm.toggleCheck(shareID: share.id, nodeID: "dir-videos-ep1")
        let dirNode = try XCTUnwrap(share.rootNodes.first(where: { $0.id == "dir-videos" }))
        XCTAssertEqual(dirNode.checkState, .mixed)

        // Picked entries should include root-file and ep2 (not whole folder)
        let pickedIDs = Set(vm.pickedEntries(for: share).map(\.id))
        XCTAssertEqual(pickedIDs, ["root-file", "dir-videos-ep2"])

        // Uncheck second child -> parent becomes .off
        await vm.toggleCheck(shareID: share.id, nodeID: "dir-videos-ep2")
        XCTAssertEqual(dirNode.checkState, .off)

        // Enqueue selected submits only picked entries
        let addResult = try await vm.enqueueSelected(shareID: share.id)
        XCTAssertEqual(addResult?.added.map(\.name), ["说明.pdf"])
    }

    func testPanInDirectorySearchTriggersListTreeAndSelectOnly() async throws {
        let engine = MockPanEngine()
        let vm = PanViewModel(panEngine: engine, library: FakeLibrary())

        await vm.openShare(link: PanLink(provider: .quark, url: "https://pan.quark.cn/s/tree", id: "tree"))
        let share = try XCTUnwrap(vm.shares.first)

        // Search triggers listTree for unloaded folder and auto-expands matching parent
        await vm.searchInShare(shareID: share.id, query: "Special")
        let treeCalls = await engine.listTreeCallCount
        XCTAssertEqual(treeCalls, 1)
        XCTAssertEqual(vm.searchHitCount(for: share), 1)
        let visible = vm.visibleNodes(for: share)
        XCTAssertTrue(visible.contains(where: { $0.name == "Special_Bonus.mkv" }))

        await vm.selectOnlySearchMatches(shareID: share.id)
        let picked = vm.pickedEntries(for: share)
        XCTAssertEqual(picked.map(\.name), ["Special_Bonus.mkv"])

        // Clearing search collapses auto-expanded folder
        await vm.searchInShare(shareID: share.id, query: "")
        let dirNode = try XCTUnwrap(share.rootNodes.first(where: { $0.id == "dir-videos" }))
        XCTAssertFalse(dirNode.isExpanded)
    }

    /// The app sleeps while the user scans the saved code in the drive's own app, so a request can time out.
    func testPanQRLoginGoesOnAfterLostRequestsAndStops() async throws {
        let engine = MockPanEngine()
        let vm = PanViewModel(panEngine: engine, library: FakeLibrary())
        let cases: [(failures: Int, answer: PanQRPollStatus, succeeds: Bool, polls: Int)] = [
            (2, .confirmed, true, 3), (1, .expired, false, 2), (1, .error, false, 2), (1000, .confirmed, false, maxFailedLoginChecks)
        ]
        for (failures, answer, succeeds, polls) in cases {
            await engine.setQRPoll(failures: failures, result: answer)
            try await vm.startQRLogin(provider: .baidu)
            let confirmed = await vm.waitForQRLogin(interval: .milliseconds(1))
            let asked = await engine.qrPolls
            XCTAssertEqual(confirmed, succeeds)
            XCTAssertEqual(asked, polls)
        }

        // Cancelling the login, or the task when the sheet closes, ends it during the errors.
        for closesSheet in [true, false] {
            await engine.setQRPoll(failures: 1000)
            try await vm.startQRLogin(provider: .baidu)
            let wait = Task { await vm.waitForQRLogin(interval: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(100))
            if closesSheet { wait.cancel() } else { vm.cancelQRLogin() }
            let confirmed = await wait.value
            let asked = await engine.qrPolls
            XCTAssertFalse(confirmed)
            XCTAssertLessThan(asked, 10)
        }

        // The sheet was closed before the code arrived.
        vm.cancelQRLogin()
        let start = Task { try await vm.startQRLogin(provider: .baidu) }
        start.cancel()
        _ = await start.result
        XCTAssertNil(vm.activeQRLogin)
    }

    func testPanAccountsQRPikPakAndCaptchaLifecycle() async throws {
        let engine = MockPanEngine()
        let vm = PanViewModel(panEngine: engine, library: FakeLibrary())

        await vm.refreshAccounts()
        XCTAssertEqual(vm.accounts.count, 5)

        // Baidu QR start + poll confirmation
        try await vm.startQRLogin(provider: .baidu)
        XCTAssertEqual(vm.activeQRLogin?.provider, .baidu)
        let poll = try await vm.pollQRLogin()
        XCTAssertEqual(poll?.status, .confirmed)
        XCTAssertNil(vm.activeQRLogin)
        XCTAssertTrue(vm.accounts.first(where: { $0.provider == .baidu })?.loggedIn == true)

        // PikPak browser link & token login + logout
        try await vm.startQRLogin(provider: .pikpak)
        XCTAssertNotNil(vm.activeQRLogin?.qr.browserLink)
        let pikpakAcc = try await vm.loginWithToken(provider: .pikpak, token: "sample-token")
        XCTAssertTrue(pikpakAcc.loggedIn)
        try await vm.logout(provider: .pikpak)
        let loggedOut = await engine.loggedOutProviders
        XCTAssertEqual(loggedOut, [.pikpak])

        // Captcha event handling: asked -> refresh -> submit
        let challenge = PanCaptchaChallenge(id: "cap-1", provider: .baidu, imageDataURI: "", prompt: "请输入验证码")
        await engine.setPendingCaptchas([challenge])
        await vm.handleEngineEvent(.captchaAsked)
        XCTAssertEqual(vm.activeCaptcha?.id, "cap-1")

        try await vm.refreshCaptcha()
        let refreshed = await engine.refreshedCaptchaIDs
        XCTAssertEqual(refreshed, ["cap-1"])

        try await vm.submitCaptcha(code: "ABCD")
        XCTAssertNil(vm.activeCaptcha)
        let submitted = await engine.submittedCaptchaCodes
        XCTAssertEqual(submitted.first?.code, "ABCD")
    }

    // MARK: - Telegram Tests

    func testTelegramAPIQRAndPhone2FALoginFlow() async throws {
        let engine = MockPanEngine()
        await engine.setTgRequires2FA(true)
        let vm = TelegramViewModel(panEngine: engine)

        // Configure custom API credentials
        try await vm.saveAPICredentials(apiID: 123456, apiHash: "abcdef1234567890abcdef1234567890")
        XCTAssertTrue(vm.status.hasAPI)
        XCTAssertEqual(vm.status.apiID, 123456)

        // Phone + code -> requires 2FA password -> succeeds
        try await vm.sendPhoneCode(phone: "+8613800138000")
        XCTAssertEqual(vm.loginState?.stage, "code")

        try await vm.submitCode("12345")
        XCTAssertFalse(vm.status.loggedIn)
        XCTAssertEqual(vm.loginState?.stage, "password")

        try await vm.submitPassword("my-2fa-secret")
        XCTAssertTrue(vm.status.loggedIn)
        XCTAssertEqual(vm.status.user?.displayName, "TwoFAUser")
        XCTAssertNil(vm.loginState)

        // Logout clears dialogs & login state
        try await vm.loadDialogs()
        XCTAssertTrue(vm.dialogs.contains(where: { $0.url == TelegramViewModel.savedMessagesURL }))
        try await vm.logout()
        XCTAssertFalse(vm.status.loggedIn)
        XCTAssertTrue(vm.dialogs.isEmpty)
    }

    func testTelegramChannelCategoriesFilterSelectionAndBatchDownload() async throws {
        let engine = MockPanEngine()
        let postItem = TelegramMediaItem(id: "post-1", messageID: 99, kind: .post, name: "featured.mp4", title: "置顶视频", sizeBytes: 15_000_000)
        await engine.setTgOpenPostItems([postItem])
        let vm = TelegramViewModel(panEngine: engine)

        try await vm.openChannel(url: "https://t.me/swift_news/99")
        XCTAssertEqual(vm.selectedKind, .post)
        XCTAssertEqual(vm.availableKinds.first, .post)
        XCTAssertEqual(vm.visibleItems.count, 1)
        XCTAssertTrue(vm.selectedItemIDs.contains("post-1"))

        // Switch to video category & scan
        await vm.switchKind(.video)
        try await vm.scan(kind: .video)
        XCTAssertEqual(vm.visibleItems.count, 2)

        // Scan progress event updates scanProgressNote
        vm.handleEngineEvent(.tgScanProgress(TelegramScanProgress(sessionID: "tg-sess-1", kind: "video", loaded: 40, total: 100)))
        XCTAssertEqual(vm.scanProgressNote, "正在扫描 40 / 100")

        // Keyword filter narrows visible items
        vm.filterText = "Metal"
        XCTAssertEqual(vm.visibleItems.map(\.id), ["vid-2"])

        // Multi-select & batch enqueue
        vm.selectedItemIDs.removeAll()
        vm.selectAllVisible()
        XCTAssertEqual(vm.selectedItemIDs, ["vid-2"])

        let result = try await vm.enqueueSelected()
        XCTAssertEqual(result?.added.count, 1)
        XCTAssertTrue(vm.queuedItemIDs.contains("vid-2"))
        XCTAssertTrue(vm.selectedItemIDs.isEmpty)
    }

    func testDataURIImageDecoderHandlesValidAndInvalidInputs() {
        XCTAssertNil(DataURIImageDecoder.decode(""))
        XCTAssertNil(DataURIImageDecoder.decode("not-base64!!!"))
        // Minimal valid 1x1 transparent PNG
        let pngDataURI = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
        XCTAssertNotNil(DataURIImageDecoder.decode(pngDataURI))
    }

    func testQRPhotoSaverValidatesImagePermissionAndSaves() async {
        let validPNG = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="

        let invalidResult = await QRPhotoSaver.saveDataURI(
            "",
            requestAuthorization: { .authorized },
            performSave: { _ in XCTFail("Should not attempt save on invalid image") }
        )
        guard case .failure(.invalidImage) = invalidResult else {
            return XCTFail("Expected .failure(.invalidImage), got \(invalidResult)")
        }

        let deniedResult = await QRPhotoSaver.saveDataURI(
            validPNG,
            requestAuthorization: { .denied },
            performSave: { _ in XCTFail("Should not attempt save when permission denied") }
        )
        guard case .failure(.permissionDenied) = deniedResult else {
            return XCTFail("Expected .failure(.permissionDenied), got \(deniedResult)")
        }

        let savedCounter = OSAllocatedUnfairLock(initialState: 0)
        let okResult = await QRPhotoSaver.saveDataURI(
            validPNG,
            requestAuthorization: { .authorized },
            performSave: { image in
                XCTAssertGreaterThan(image.size.width, 0)
                savedCounter.withLock { $0 += 1 }
            }
        )
        if case .failure(let err) = okResult {
            XCTFail("Expected success, got \(err)")
        }
        XCTAssertEqual(savedCounter.withLock { $0 }, 1)
    }

    func testTelegramLoginDefaultsToPhoneOnIPhoneAndQROnIPad() {
        XCTAssertEqual(TelegramLoginSheet.defaultLoginTab(hasAPI: false, idiom: .phone), .api)
        XCTAssertEqual(TelegramLoginSheet.defaultLoginTab(hasAPI: false, idiom: .pad), .api)
        XCTAssertEqual(TelegramLoginSheet.defaultLoginTab(hasAPI: true, idiom: .phone), .phone)
        XCTAssertEqual(TelegramLoginSheet.defaultLoginTab(hasAPI: true, idiom: .pad), .qr)
    }
}
