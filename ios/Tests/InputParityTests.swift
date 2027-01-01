import CoreKit
import Foundation
import PanKit
import XCTest
@testable import LinkDownloader

// MARK: - Test Doubles for Input Parity (Group C: #3, #6, #29)

private actor ConcurrencyTrackingParseService: ParseService {
    var unwrappedMap: [String: String] = [:]
    var delayNanoseconds: UInt64 = 0
    private(set) var currentInFlight = 0
    private(set) var maxObservedInFlight = 0
    private(set) var startedURLs: [String] = []

    func setDelay(nanoseconds: UInt64) {
        delayNanoseconds = nanoseconds
    }

    func setUnwrap(from raw: String, to unwrapped: String) {
        unwrappedMap[raw] = unwrapped
    }

    func unwrapLinks(in text: String) async -> String {
        unwrappedMap[text] ?? text
    }

    func extractURLs(from text: String) async -> [String] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return detector.matches(in: text, options: [], range: range).compactMap { $0.url?.absoluteString }
    }

    func noLinkReason(for text: String) async -> String? {
        "没有找到可识别的链接"
    }

    func needsQueue(url: String) async -> Bool { false }

    func parse(url: String) async throws -> ParsedMedia {
        ParsedMedia(
            id: "media-\(abs(url.hashValue))",
            key: "key-\(url)",
            title: "视频 \(url)",
            platform: "B站",
            sourceURL: url,
            options: [MediaOption(id: 0, label: "1080P", container: "mp4", sizeBytes: 10_000, tag: "1080P", resolution: 1080)]
        )
    }

    func parseOutcome(
        url: String,
        probeCollection: Bool,
        cardID: String,
        onNote: @escaping @Sendable (String) -> Bool
    ) async throws -> ParseOutcome {
        currentInFlight += 1
        if currentInFlight > maxObservedInFlight {
            maxObservedInFlight = currentInFlight
        }
        startedURLs.append(url)
        defer { currentInFlight -= 1 }

        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return .video(try await parse(url: url))
    }

    func cancel(cardID: String) async {}
    func collectionEntries(key: String) async throws -> PlaylistSheet { PlaylistSheet(key: key, kind: "合集", title: "合集") }
    func collectionSwitch(key: String, source: String) async throws -> [EpisodeEntry] { [] }
    func biliFavorites() async throws -> PlaylistSheet { PlaylistSheet(key: "fav", kind: "收藏夹", title: "收藏夹") }
    func downloadCover(mediaKey: String, outputDirectory: URL) async throws -> URL { outputDirectory.appendingPathComponent("cover.jpg") }
    func fetchComments(
        url: String,
        options: CommentFetchOptions,
        outputRoot: URL,
        jobID: String,
        onProgress: @escaping @Sendable (CommentProgress) -> Void
    ) async throws -> CommentFetchResult {
        CommentFetchResult(key: "c", title: "c", outputDirectory: outputRoot.path, folderName: "c", files: [:])
    }
    func cancelComments(jobID: String) async {}
}

private actor MultiDetectPanEngine: PanEngine {
    var panLinksToReturn: [PanLink] = []
    var tgLinksToReturn: [TelegramLink] = []
    private(set) var detectedTexts: [String] = []

    func configure(panLinks: [PanLink], tgLinks: [TelegramLink] = []) {
        panLinksToReturn = panLinks
        tgLinksToReturn = tgLinks
    }

    func start() async throws {}
    func stop() async {}
    func ping() async throws -> String { "mock" }
    func events() async -> AsyncStream<PanEngineEvent> { AsyncStream { $0.finish() } }
    func cancelRequest(_ requestID: Int64) async {}

    func detect(text: String) async -> PanDetectResult? {
        guard let first = await detectAll(text: text).first else { return nil }
        return PanDetectResult(
            provider: first.provider,
            normalizedURL: first.url,
            extractionCode: first.pwd.isEmpty ? nil : first.pwd,
            link: first
        )
    }

    func detectAll(text: String) async -> [PanLink] {
        detectedTexts.append(text)
        if !panLinksToReturn.isEmpty {
            return panLinksToReturn
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasSuffix(".torrent"), FileManager.default.fileExists(atPath: trimmed) {
            return [PanLink(provider: .torrent, url: trimmed, id: "file-torrent", extra: ["kind": "file"])]
        }
        return []
    }

    func tgDetect(text: String) async -> [TelegramLink] {
        tgLinksToReturn
    }

    func openShare(link: PanLink, password: String?) async throws -> PanOpenShareResult {
        PanOpenShareResult(sessionID: "s1", provider: link.provider, title: link.url)
    }
    func listShare(url: String, code: String?) async throws -> [PanShareEntry] { [] }
    func listDir(sessionID: String, dirID: String) async throws -> [PanShareEntry] { [] }
    func listTree(sessionID: String, ids: [String]) async throws -> [String: [PanShareEntry]] { [:] }
    func addShareTasks(sessionID: String, entries: [PanShareEntry], saveDir: String) async throws -> PanAddTasksResult { PanAddTasksResult() }
    func closeShare(sessionID: String) async {}
    func downloadNote(sessionID: String) async throws -> String { "" }
    func stageNote(sessionID: String, sizes: [Int64], folders: Int) async throws -> PanStageNote { PanStageNote() }
    func accounts() async throws -> [PanAccount] { [] }
    func startQRLogin(provider: PanProvider) async throws -> PanQRLogin { PanQRLogin(id: "q", imageDataURI: "", hint: "") }
    func pollQRLogin(provider: PanProvider, qrID: String) async throws -> PanQRPollResult { PanQRPollResult(status: .waiting) }
    func loginWithToken(provider: PanProvider, token: String) async throws -> PanAccount { PanAccount(provider: provider) }
    func refreshAccount(provider: PanProvider, force: Bool) async throws -> PanAccount { PanAccount(provider: provider) }
    func logout(provider: PanProvider) async throws {}
    func pendingCaptchas() async throws -> [PanCaptchaChallenge] { [] }
    func submitCaptcha(id: String, code: String) async throws {}
    func cancelCaptcha(id: String) async throws {}
    func refreshCaptcha(id: String) async throws {}
    func listTasks() async throws -> [PanTask] { [] }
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
    func tgStatus() async throws -> TelegramStatus { TelegramStatus() }
    func tgConfig(proxy: String) async throws {}
    func tgSetAPI(apiID: Int, apiHash: String) async throws -> TelegramStatus { TelegramStatus() }
    func tgLoginQR() async throws -> TelegramLoginState { TelegramLoginState() }
    func tgLoginState() async throws -> TelegramLoginState { TelegramLoginState() }
    func tgSendCode(phone: String) async throws -> TelegramLoginState { TelegramLoginState() }
    func tgResendCode() async throws -> TelegramLoginState { TelegramLoginState() }
    func tgSignIn(code: String) async throws -> TelegramStatus { TelegramStatus() }
    func tgPassword(_ password: String) async throws -> TelegramStatus { TelegramStatus() }
    func tgCancelLogin() async {}
    func tgLogout() async throws {}
    func tgDialogs() async throws -> [TelegramDialog] { [] }
    func tgOpen(url: String) async throws -> TelegramOpenResult { TelegramOpenResult(sessionID: "tg", url: url, title: "tg") }
    func tgScan(sessionID: String, kind: TelegramMediaKind, limit: Int) async throws -> TelegramScanResult { TelegramScanResult() }
    func tgThumbs(sessionID: String, ids: [String]) async throws -> [String: String] { [:] }
    func tgDownload(sessionID: String, ids: [String], saveDir: String) async throws -> PanAddTasksResult { PanAddTasksResult() }
    func tgClose(sessionID: String) async {}
}

// MARK: - Group C Parity Unit Tests (#3, #6, #29)

@MainActor
final class InputParityTests: XCTestCase {

    // MARK: - #3 Mixed Input Splitting, Full PanLink (with pwd), Concurrent Parse (max 3)

    func testClassifyInputSplitsMixedVideoPanTorrentAndTelegramLinks() async {
        let parseService = ConcurrencyTrackingParseService()
        let panEngine = MultiDetectPanEngine()

        let baiduLink = PanLink(
            provider: .baidu,
            url: "https://pan.baidu.com/s/1abcXYZ",
            id: "1abcXYZ",
            pwd: "8888"
        )
        let magnetLink = PanLink(
            provider: .torrent,
            url: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
            id: "0123456789abcdef0123456789abcdef01234567",
            extra: ["kind": "magnet"]
        )
        let fakeTGInPan = PanLink(provider: .telegram, url: "https://t.me/swift_channel/42", id: "tg-dup")
        let tgLink = TelegramLink(url: "https://t.me/swift_channel/42", username: "swift_channel", postID: 42)
        await panEngine.configure(panLinks: [baiduLink, magnetLink, fakeTGInPan], tgLinks: [tgLink])

        let vm = HomeViewModel(
            parseService: parseService,
            downloadQueue: FakeDownloadQueue(),
            panEngine: panEngine
        )

        let mixed = """
        看这个视频 https://www.bilibili.com/video/BV1GJ411x7h7
        百度网盘 https://pan.baidu.com/s/1abcXYZ 提取码: 8888
        磁力 magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567
        种子地址 https://example.com/linux.torrent
        频道 https://t.me/swift_channel/42
        """

        let route = await vm.classifyInput(mixed)
        guard case .mixed(let videoURLs, let panLinks, let telegramLinks) = route else {
            return XCTFail("Expected .mixed route, got \(route)")
        }

        XCTAssertEqual(videoURLs, ["https://www.bilibili.com/video/BV1GJ411x7h7"])
        XCTAssertEqual(panLinks, [baiduLink, magnetLink])
        XCTAssertEqual(panLinks.first?.pwd, "8888")
        XCTAssertEqual(telegramLinks, [tgLink])
    }

    func testFormatPanLinksPayloadPreservesExtractionCodeAndMegaKey() {
        let baidu = PanLink(provider: .baidu, url: "https://pan.baidu.com/s/1abcXYZ", id: "1abcXYZ", pwd: "8888")
        let quarkAlreadyHasPwd = PanLink(provider: .quark, url: "https://pan.quark.cn/s/abcd?pwd=1234", id: "abcd", pwd: "1234")
        let megaWithExtraKey = PanLink(provider: .mega, url: "https://mega.nz/file/12345678", id: "12345678", extra: ["key": "SecretKey12345678901234"])
        let localTorrent = PanLink(provider: .torrent, url: "/tmp/torrents/ubuntu.torrent", id: "u1234")

        let payload = HomeViewModel.formatPanLinksPayload([baidu, quarkAlreadyHasPwd, megaWithExtraKey, localTorrent])
        let lines = payload.components(separatedBy: "\n")

        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0], "https://pan.baidu.com/s/1abcXYZ?pwd=8888")
        XCTAssertEqual(lines[1], "https://pan.quark.cn/s/abcd?pwd=1234")
        XCTAssertEqual(lines[2], "https://mega.nz/file/12345678 密钥: SecretKey12345678901234")
        XCTAssertEqual(lines[3], "/tmp/torrents/ubuntu.torrent")
    }

    func testAppRouterStagesAndPromotesPanAndTelegramLinksWithPassword() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "router-pan")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let router = AppRouter(torrentCachesDirectory: tempRoot)
        let baidu = PanLink(provider: .baidu, url: "https://pan.baidu.com/s/1abcXYZ", id: "1abcXYZ", pwd: "9999")
        let tg = TelegramLink(url: "https://t.me/swift_channel/7", username: "swift_channel", postID: 7)

        // Stage while staying on .home (mixed input case): pendingInputText must stay empty on .home.
        router.stagePanLinks([baidu], payload: HomeViewModel.formatPanLinksPayload([baidu]), navigateNow: false)
        router.stageTelegramLinks([tg], payload: HomeViewModel.formatTelegramLinksPayload([tg]), navigateNow: false)

        XCTAssertEqual(router.destination, .home)
        XCTAssertTrue(router.pendingInputText.isEmpty)
        XCTAssertTrue(router.hasQueuedPanLinks)
        XCTAssertTrue(router.hasQueuedTelegramLinks)
        XCTAssertEqual(router.pendingPanLinks.first?.pwd, "9999")

        // Navigating to .pan promotes the pan payload (with pwd) to pendingInputText.
        router.navigate(to: .pan)
        XCTAssertEqual(router.pendingInputText, "https://pan.baidu.com/s/1abcXYZ?pwd=9999")
        XCTAssertFalse(router.hasQueuedPanLinks)
        XCTAssertTrue(router.hasQueuedTelegramLinks)

        // Navigating to .telegram promotes the queued Telegram payload.
        router.navigate(to: .telegram)
        XCTAssertEqual(router.pendingInputText, "https://t.me/swift_channel/7")
        XCTAssertFalse(router.hasQueuedTelegramLinks)
    }

    func testSubmitVideoURLsParsesConcurrentlyWithTaskGroupCappedAtThree() async {
        let parseService = ConcurrencyTrackingParseService()
        await parseService.setDelay(nanoseconds: 80_000_000)

        let vm = HomeViewModel(
            parseService: parseService,
            downloadQueue: FakeDownloadQueue(),
            panEngine: FakePanEngine()
        )

        let urls = (1...6).map { "https://www.bilibili.com/video/BV100000000\($0)" }
        await vm.submitVideoURLs(urls)

        let maxConcurrent = await parseService.maxObservedInFlight
        XCTAssertEqual(vm.readyVideoCount, 6)
        XCTAssertEqual(vm.cards.map(\.sourceURL), urls, "Intra-batch card order must be preserved under concurrent parsing")
        XCTAssertGreaterThanOrEqual(maxConcurrent, 2, "Video parsing should run concurrently instead of serially")
        XCTAssertLessThanOrEqual(maxConcurrent, HomeViewModel.maxConcurrentVideoParses)
        XCTAssertEqual(HomeViewModel.maxConcurrentVideoParses, 3)
    }

    // MARK: - #6 URL Schemes, ShareLinkPayloadBuilder & Auto-Submit Deep Links

    func testInfoPlistRegistersLinkdlMagnetAndThunderURLSchemes() throws {
        let urlTypes = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])
        let schemes = Set(
            urlTypes
                .compactMap { $0["CFBundleURLSchemes"] as? [String] }
                .flatMap { $0 }
                .map { $0.lowercased() }
        )
        XCTAssertTrue(schemes.contains("linkdl"))
        XCTAssertTrue(schemes.contains("magnet"))
        XCTAssertTrue(schemes.contains("thunder"))
    }

    func testAppRouterHandlesMagnetThunderAndShareDeepLinksWithAutoSubmit() throws {
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "router-magnet")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let router = AppRouter(torrentCachesDirectory: tempRoot)
        router.navigate(to: .settings)

        let magnetStr = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Demo"
        let magnetURL = URL(string: magnetStr)!
        let nonceBeforeMagnet = router.pendingInputNonce
        router.handleIncomingURL(magnetURL)
        XCTAssertEqual(router.destination, .home)
        XCTAssertEqual(router.pendingInputText, magnetStr)
        XCTAssertTrue(router.shouldAutoSubmitPendingInput)
        XCTAssertGreaterThan(router.pendingInputNonce, nonceBeforeMagnet)

        router.navigate(to: .pan)
        let thunderStr = "thunder://QUFodHRwOi8vZXhhbXBsZS5jb20vdmlkZW8ubXA0Wlo="
        let thunderURL = URL(string: thunderStr)!
        router.handleIncomingURL(thunderURL)
        XCTAssertEqual(router.destination, .home)
        XCTAssertEqual(router.pendingInputText, thunderStr)
        XCTAssertTrue(router.shouldAutoSubmitPendingInput)

        let shareDeepLink = ShareLinkPayloadBuilder.makeDeepLink(for: "https://www.bilibili.com/video/BV1GJ411x7h7")!
        router.handleIncomingURL(shareDeepLink)
        XCTAssertEqual(router.destination, .home)
        XCTAssertEqual(router.pendingInputText, "https://www.bilibili.com/video/BV1GJ411x7h7")
        XCTAssertTrue(router.shouldAutoSubmitPendingInput)
    }

    func testShareLinkPayloadBuilderRecognisesBareBV1ThunderAnd40CharInfohash() {
        // Bare BV1... (standalone & surrounded by text)
        XCTAssertEqual(
            ShareLinkPayloadBuilder.extractPayload(from: "BV1GJ411x7h7"),
            "https://www.bilibili.com/video/BV1GJ411x7h7"
        )
        XCTAssertEqual(
            ShareLinkPayloadBuilder.extractPayload(from: "推荐这个 B站视频 BV1GJ411x7h7 超好看！"),
            "https://www.bilibili.com/video/BV1GJ411x7h7"
        )
        // Lowercase or embedded inside alphanumeric word must not falsely match
        XCTAssertNil(ShareLinkPayloadBuilder.extractPayload(from: "bv1gj411x7h7"))
        XCTAssertNil(ShareLinkPayloadBuilder.extractPayload(from: "abcBV1GJ411x7h7def"))

        // thunder:// link
        XCTAssertEqual(
            ShareLinkPayloadBuilder.extractPayload(from: "迅雷下载（thunder://QUFodHRwOi8vZXhhbXBsZS5jb20vYS5tcDRaWg==）"),
            "thunder://QUFodHRwOi8vZXhhbXBsZS5jb20vYS5tcDRaWg=="
        )

        // Bare 40-char hex infohash
        let hash = "ABCDEF0123456789abcdef0123456789ABCDEF01"
        XCTAssertEqual(
            ShareLinkPayloadBuilder.extractPayload(from: hash),
            "magnet:?xt=urn:btih:\(hash.lowercased())"
        )
        XCTAssertEqual(
            ShareLinkPayloadBuilder.extractPayload(from: "磁力特征码：\(hash)"),
            "magnet:?xt=urn:btih:\(hash.lowercased())"
        )

        // Pan extraction code snippet preserved intact
        let panSnippet = "链接: https://pan.baidu.com/s/1abcXYZ 提取码: 8888"
        XCTAssertEqual(ShareLinkPayloadBuilder.extractPayload(from: panSnippet), panSnippet)

        // Mixed short snippet with multiple links preserved intact for main app splitter
        let mixedSnippet = "视频 https://youtu.be/dQw4w9WgXcQ\n网盘 https://pan.quark.cn/s/abc123 提取码: 1234"
        XCTAssertEqual(ShareLinkPayloadBuilder.extractPayload(from: mixedSnippet), mixedSnippet)
    }

    // MARK: - #29 Local .torrent Document Type, Cache Importer & PanEngine Handoff

    func testInfoPlistDeclaresTorrentDocumentTypeAndUTImportedType() throws {
        let docTypes = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])
        let contentTypes = docTypes
            .compactMap { $0["LSItemContentTypes"] as? [String] }
            .flatMap { $0 }
        XCTAssertTrue(contentTypes.contains("org.bittorrent.torrent"))

        let importedTypes = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UTImportedTypeDeclarations") as? [[String: Any]])
        let torrentDecl = try XCTUnwrap(importedTypes.first { ($0["UTTypeIdentifier"] as? String) == "org.bittorrent.torrent" })
        let tagSpec = try XCTUnwrap(torrentDecl["UTTypeTagSpecification"] as? [String: Any])
        let extensions = (tagSpec["public.filename-extension"] as? [String]) ?? []
        let mimeTypes = (tagSpec["public.mime-type"] as? [String]) ?? []
        XCTAssertTrue(extensions.contains("torrent"))
        XCTAssertTrue(mimeTypes.contains("application/x-bittorrent"))
    }

    func testTorrentImporterCopiesValidTorrentToCacheAndRejectsInvalidFiles() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-torrent-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cachesDir = tempRoot.appendingPathComponent("Caches", isDirectory: true)
        let sourceDir = tempRoot.appendingPathComponent("Source", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)

        // Valid .torrent payload (minimal bencode dictionary)
        let sampleBytes = Data("d8:announce25:http://tracker.local/test4:infod4:name4:demo12:piece lengthi16384e6:pieces20:12345678901234567890ee".utf8)
        let validSource = sourceDir.appendingPathComponent("my \"sample\" video.torrent")
        try sampleBytes.write(to: validSource)

        let cachedURL = try TorrentImporter.copyToCache(from: validSource, cachesDirectory: cachesDir)
        XCTAssertTrue(cachedURL.path.hasPrefix(cachesDir.appendingPathComponent("torrents").path))
        XCTAssertEqual(cachedURL.pathExtension.lowercased(), "torrent")
        XCTAssertFalse(cachedURL.lastPathComponent.contains("\""))
        XCTAssertEqual(try Data(contentsOf: cachedURL), sampleBytes)

        // Empty .torrent file rejected
        let emptySource = sourceDir.appendingPathComponent("empty.torrent")
        try Data().write(to: emptySource)
        XCTAssertThrowsError(try TorrentImporter.copyToCache(from: emptySource, cachesDirectory: cachesDir)) { error in
            XCTAssertEqual(error as? TorrentImportError, .emptyFile)
        }

        // Non-.torrent extension rejected
        let wrongExt = sourceDir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: wrongExt)
        XCTAssertThrowsError(try TorrentImporter.copyToCache(from: wrongExt, cachesDirectory: cachesDir)) { error in
            XCTAssertEqual(error as? TorrentImportError, .notATorrentFile)
        }

        // Directory named *.torrent rejected
        let dirSource = sourceDir.appendingPathComponent("folder.torrent", isDirectory: true)
        try FileManager.default.createDirectory(at: dirSource, withIntermediateDirectories: true)
        XCTAssertThrowsError(try TorrentImporter.copyToCache(from: dirSource, cachesDirectory: cachesDir)) { error in
            XCTAssertEqual(error as? TorrentImportError, .notATorrentFile)
        }
    }

    func testHomeViewModelImportTorrentCopiesToCacheAndHandsPathToPanEngine() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-vm-torrent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let sourceURL = tempRoot.appendingPathComponent("ubuntu.torrent")
        try Data("d4:infod4:name6:ubuntuee".utf8).write(to: sourceURL)

        let panEngine = MultiDetectPanEngine()
        let vm = HomeViewModel(
            parseService: ConcurrencyTrackingParseService(),
            downloadQueue: FakeDownloadQueue(),
            panEngine: panEngine,
            storagePaths: paths
        )

        let result = try await vm.importTorrent(from: sourceURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.cachedURL.path))
        XCTAssertTrue(result.cachedURL.path.hasPrefix(paths.caches.appendingPathComponent("torrents").path))
        XCTAssertEqual(result.panLinks.count, 1)
        XCTAssertEqual(result.panLinks.first?.provider, .torrent)
        XCTAssertEqual(result.panLinks.first?.url, result.cachedURL.path)

        let detectedTexts = await panEngine.detectedTexts
        XCTAssertEqual(detectedTexts, [result.cachedURL.path])
    }

    func testAppRouterHandlesIncomingTorrentFileURLByCopyingToCacheAndAutoSubmitting() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-router-torrent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cachesDir = tempRoot.appendingPathComponent("Caches", isDirectory: true)
        let sourceURL = tempRoot.appendingPathComponent("wechat-share.torrent")
        try Data("d4:infod4:name4:demoee".utf8).write(to: sourceURL)

        let router = AppRouter(torrentCachesDirectory: cachesDir)
        router.navigate(to: .settings)

        await router.handleIncomingTorrentURL(sourceURL)

        XCTAssertEqual(router.destination, .home)
        XCTAssertTrue(router.shouldAutoSubmitPendingInput)
        XCTAssertTrue(router.pendingInputText.hasPrefix(cachesDir.appendingPathComponent("torrents").path))
        XCTAssertTrue(router.pendingInputText.hasSuffix(".torrent"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: router.pendingInputText))
    }
}
