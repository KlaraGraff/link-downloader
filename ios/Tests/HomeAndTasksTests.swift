import CoreKit
import Foundation
import Network
import PanKit
import XCTest
@testable import LinkDownloader

// MARK: - Configurable Test Doubles

private actor MockParseService: ParseService {
    var unwrappedMap: [String: String] = [:]
    var noLinkReasonText: String? = "没有找到可识别的链接，请粘贴完整网址"
    var queuedHosts: Set<String> = ["douyin.com"]
    var outcomesByURL: [String: Result<ParseOutcome, Error>] = [:]
    var parseNotesByURL: [String: [String]] = [:]
    var collectionSheet: PlaylistSheet?
    var switchedEntriesBySource: [String: [EpisodeEntry]] = [:]
    var cancelledCardIDs: [String] = []
    var cancelledCommentJobIDs: [String] = []
    var parseCallCountByURL: [String: Int] = [:]
    var lastNoteReturnValues: [Bool] = []
    var commentProgressSteps: [CommentProgress] = []
    var commentDelayNanoseconds: UInt64 = 0

    func setOutcome(_ outcome: Result<ParseOutcome, Error>, for url: String) {
        outcomesByURL[url] = outcome
    }

    func setNotes(_ notes: [String], for url: String) {
        parseNotesByURL[url] = notes
    }

    func setUnwrap(from raw: String, to unwrapped: String) {
        unwrappedMap[raw] = unwrapped
    }

    func setCollectionSheet(_ sheet: PlaylistSheet) {
        collectionSheet = sheet
    }

    func setSwitchedEntries(_ entries: [EpisodeEntry], for source: String) {
        switchedEntriesBySource[source] = entries
    }

    func setCommentProgressSteps(_ steps: [CommentProgress], delayNanoseconds: UInt64 = 0) {
        commentProgressSteps = steps
        commentDelayNanoseconds = delayNanoseconds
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
        noLinkReasonText
    }

    func needsQueue(url: String) async -> Bool {
        queuedHosts.contains { url.lowercased().contains($0) }
    }

    func parse(url: String) async throws -> ParsedMedia {
        ParsedMedia(
            id: "media-\(abs(url.hashValue))",
            key: "key-\(url)",
            title: "视频 \(url)",
            platform: "B站",
            sourceURL: url,
            durationSeconds: 300,
            options: [
                MediaOption(id: 0, label: "1080P 高清", container: "mp4", sizeBytes: 100_000_000, tag: "1080P", resolution: 1080, streamCount: 2),
                MediaOption(id: 1, label: "720P 标清", container: "mp4", sizeBytes: 50_000_000, tag: "720P", resolution: 720, streamCount: 2),
                MediaOption(id: 2, label: "480P 流畅", container: "mp4", sizeBytes: 25_000_000, tag: "480P", resolution: 480, streamCount: 1)
            ],
            uploader: "测试UP主",
            hasDanmaku: true,
            commentCount: 256
        )
    }

    func parseOutcome(
        url: String,
        probeCollection: Bool,
        cardID: String,
        onNote: @escaping @Sendable (String) -> Bool
    ) async throws -> ParseOutcome {
        parseCallCountByURL[url, default: 0] += 1
        if let notes = parseNotesByURL[url] {
            for note in notes {
                let alive = onNote(note)
                lastNoteReturnValues.append(alive)
                if !alive {
                    throw PythonBridgeError.cancelled
                }
            }
        }
        if let configured = outcomesByURL[url] {
            return try configured.get()
        }
        let media = try await parse(url: url)
        return .video(media)
    }

    func cancel(cardID: String) async {
        cancelledCardIDs.append(cardID)
    }

    func collectionEntries(key: String) async throws -> PlaylistSheet {
        if let collectionSheet { return collectionSheet }
        return PlaylistSheet(
            key: key,
            kind: "合集",
            title: "默认合集",
            platform: "B站",
            entries: [
                EpisodeEntry(index: 0, url: "https://www.bilibili.com/video/BV1000000001", title: "第一集", durationSeconds: 120),
                EpisodeEntry(index: 1, url: "https://www.bilibili.com/video/BV1000000002", title: "第二集", durationSeconds: 240)
            ],
            episodeCount: 2,
            activeSource: "season",
            sources: [
                EpisodeSource(key: "season", label: "合集列表", count: 2),
                EpisodeSource(key: "pages", label: "分P列表", count: 3)
            ]
        )
    }

    func collectionSwitch(key: String, source: String) async throws -> [EpisodeEntry] {
        switchedEntriesBySource[source] ?? [
            EpisodeEntry(index: 0, url: "https://www.bilibili.com/video/BV2000000001", title: "切换后第 1 集", durationSeconds: 90)
        ]
    }

    func biliFavorites() async throws -> PlaylistSheet {
        PlaylistSheet(key: "bililist:fav", kind: "收藏夹", title: "我的收藏夹", platform: "B站")
    }

    func downloadCover(mediaKey: String, outputDirectory: URL) async throws -> URL {
        outputDirectory.appendingPathComponent("\(mediaKey)-cover.jpg")
    }

    func fetchComments(
        url: String,
        options: CommentFetchOptions,
        outputRoot: URL,
        jobID: String,
        onProgress: @escaping @Sendable (CommentProgress) -> Void
    ) async throws -> CommentFetchResult {
        for step in commentProgressSteps {
            onProgress(step)
            if commentDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: commentDelayNanoseconds)
            }
            if cancelledCommentJobIDs.contains(jobID) {
                return CommentFetchResult(
                    key: "comments-stopped",
                    title: "已停止导出",
                    outputDirectory: outputRoot.path,
                    folderName: "stopped-folder",
                    files: ["html": "comments.html"],
                    mainCount: step.fetchedMain,
                    subCount: step.fetchedSub,
                    pictureCount: step.fetchedPictures,
                    stoppedEarly: true
                )
            }
        }
        return CommentFetchResult(
            key: "comments-done",
            title: "测试视频评论",
            outputDirectory: outputRoot.path,
            folderName: "test-comments",
            files: ["html": "comments.html", "csv": "comments.csv"],
            mainCount: 80,
            subCount: 120,
            pictureCount: 5,
            stoppedEarly: false
        )
    }

    func cancelComments(jobID: String) async {
        cancelledCommentJobIDs.append(jobID)
    }
}

private actor ControllableNetGuard: NetGuard {
    var policy: MeteredNetworkPolicy
    private var state: NetworkPathState
    private var continuations: [UUID: AsyncStream<NetworkPathState>.Continuation] = [:]

    init(policy: MeteredNetworkPolicy = .ask, state: NetworkPathState = .wifi) {
        self.policy = policy
        self.state = state
    }

    var isBlocked: Bool {
        switch policy {
        case .allow: return false
        case .ask, .wifiOnly: return state == .cellular || state == .constrained
        }
    }

    func currentState() async -> NetworkPathState {
        state
    }

    func setPolicy(_ policy: MeteredNetworkPolicy) async {
        self.policy = policy
    }

    func pushState(_ newState: NetworkPathState) async {
        state = newState
        for cont in continuations.values {
            cont.yield(newState)
        }
    }

    func stateStream() async -> AsyncStream<NetworkPathState> {
        let id = UUID()
        let initial = state
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.yield(initial)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }
}

// MARK: - Home & Tasks Comprehensive Tests (WO-05)

@MainActor
final class HomeAndTasksTests: XCTestCase {

    // MARK: 1. Link Classification & Routing

    func testClassifyInputRoutesVideoPanTelegramAndNoLinkReason() async {
        let mockParse = MockParseService()
        await mockParse.setUnwrap(from: "分享口令 https://b23.tv/abc", to: "https://www.bilibili.com/video/BV1GJ411x7h7")
        let vm = HomeViewModel(
            parseService: mockParse,
            downloadQueue: FakeDownloadQueue(),
            panEngine: FakePanEngine()
        )

        // Video URL (after unwrap)
        let videoRoute = await vm.classifyInput("分享口令 https://b23.tv/abc")
        XCTAssertEqual(videoRoute, .videoURLs(["https://www.bilibili.com/video/BV1GJ411x7h7"]))

        // Pan URL
        let panRoute = await vm.classifyInput("https://pan.baidu.com/s/1abcXYZ")
        if case .panLinks(let links) = panRoute {
            XCTAssertEqual(links.first?.provider, .baidu)
        } else {
            XCTFail("Expected pan link classification")
        }

        // Telegram URL takes priority over generic URL extraction
        let tgRoute = await vm.classifyInput("https://t.me/swift_channel/42")
        if case .telegramLinks(let links) = tgRoute {
            XCTAssertEqual(links.first?.url, "https://t.me/swift_channel/42")
        } else {
            XCTFail("Expected telegram link classification")
        }

        // Unrecognized text falls back to noLinkReason
        let unknownRoute = await vm.classifyInput("这里面完全没有网址")
        XCTAssertEqual(unknownRoute, .none(reason: "没有找到可识别的链接，请粘贴完整网址"))
    }

    // MARK: 2. Multi-Card Batch Ordering & Parsing Note Callback

    func testMultiCardBatchOrderingKeepsNewerBatchFirstAndPreservesIntraBatchOrder() async {
        let mockParse = MockParseService()
        let vm = HomeViewModel(parseService: mockParse, downloadQueue: FakeDownloadQueue(), panEngine: FakePanEngine())

        let url1 = "https://www.bilibili.com/video/BV1000000001"
        let url2 = "https://www.bilibili.com/video/BV1000000002"
        let url3 = "https://www.bilibili.com/video/BV1000000003"
        let url4 = "https://www.bilibili.com/video/BV1000000004"

        await vm.submitVideoURLs([url1, url2])
        await vm.submitVideoURLs([url3, url4])

        XCTAssertEqual(vm.cards.map(\.sourceURL), [url3, url4, url1, url2])
        XCTAssertEqual(vm.cards.map(\.batchNumber), [2, 2, 1, 1])
        XCTAssertEqual(vm.readyVideoCount, 4)
    }

    func testMultipleVideosOutcomeExpandsInOrderAfterAnchorCard() async {
        let mockParse = MockParseService()
        let src = "https://example.com/multi"
        let m1 = ParsedMedia(id: "m1", key: "k1", title: "第 1 段", platform: "X", sourceURL: "https://example.com/1")
        let m2 = ParsedMedia(id: "m2", key: "k2", title: "第 2 段", platform: "X", sourceURL: "https://example.com/2")
        let m3 = ParsedMedia(id: "m3", key: "k3", title: "第 3 段", platform: "X", sourceURL: "https://example.com/3")
        await mockParse.setOutcome(.success(.multipleVideos([m1, m2, m3])), for: src)

        let vm = HomeViewModel(parseService: mockParse, downloadQueue: FakeDownloadQueue(), panEngine: FakePanEngine())
        await vm.submitVideoURLs([src])

        XCTAssertEqual(vm.cards.count, 3)
        XCTAssertEqual(vm.cards.compactMap { $0.parsedMedia?.title }, ["第 1 段", "第 2 段", "第 3 段"])
    }

    func testParseNoteCallbackReportsAliveAndUpdatesNoteWithoutBlocking() async {
        let mockParse = MockParseService()
        let url = "https://www.douyin.com/video/7123456"
        await mockParse.setNotes(["正在重试第 1 次…", "正在获取清晰度…"], for: url)

        let vm = HomeViewModel(parseService: mockParse, downloadQueue: FakeDownloadQueue(), panEngine: FakePanEngine())
        await vm.submitVideoURLs([url])

        let returns = await mockParse.lastNoteReturnValues
        XCTAssertEqual(returns, [true, true])
        XCTAssertEqual(vm.readyVideoCount, 1)
    }

    // MARK: 3. Error Card Action Mapping & Retry Behavior

    func testErrorCardActionPlanMapsAllParseErrorActionsAccurately() {
        let biliLogin = ErrorCardActionPlan(error: ParseErrorInfo(
            title: "需要登录 B站",
            body: "请先扫码登录",
            action: .login,
            site: "bilibili.com",
            isDead: false,
            helpTopic: "bili_login",
            isOutdated: false
        ))
        XCTAssertEqual(biliLogin.primaryAction, .openLogin(label: "登录 B站", isProminent: true))
        XCTAssertTrue(biliLogin.showsRetry)
        XCTAssertTrue(biliLogin.showsHelp)
        XCTAssertFalse(biliLogin.showsCheckCoreUpdate)

        let loginAgain = ErrorCardActionPlan(error: ParseErrorInfo(
            title: "登录已过期",
            body: "请重新登录",
            action: .loginAgain,
            site: "douyin.com"
        ))
        XCTAssertEqual(loginAgain.primaryAction, .openLogin(label: "重新登录", isProminent: true))

        let maybeLogin = ErrorCardActionPlan(error: ParseErrorInfo(
            title: "可能需要登录",
            body: "登录后可能可以解析",
            action: .maybeLogin,
            site: "x.com"
        ))
        XCTAssertEqual(maybeLogin.primaryAction, .openLogin(label: "登录这个网站", isProminent: false))

        let importCookies = ErrorCardActionPlan(error: ParseErrorInfo(
            title: "需要导入 cookies.txt",
            body: "YouTube 需导入登录信息",
            action: .importCookies,
            site: "youtube.com",
            isDead: true,
            isOutdated: true
        ))
        XCTAssertEqual(importCookies.primaryAction, .importCookies(label: "导入登录信息"))
        XCTAssertFalse(importCookies.showsRetry)
        XCTAssertTrue(importCookies.showsCheckCoreUpdate)
    }

    func testRetryAllFailedSkipsDeadErrorCards() async {
        let mockParse = MockParseService()
        let liveErrURL = "https://example.com/transient"
        let deadErrURL = "https://example.com/deleted"

        await mockParse.setOutcome(
            .failure(ParseErrorInfo(title: "网络超时", body: "稍后重试", isDead: false)),
            for: liveErrURL
        )
        await mockParse.setOutcome(
            .failure(ParseErrorInfo(title: "视频已删除", body: "原视频不存在", isDead: true)),
            for: deadErrURL
        )

        let vm = HomeViewModel(parseService: mockParse, downloadQueue: FakeDownloadQueue(), panEngine: FakePanEngine())
        await vm.submitVideoURLs([liveErrURL, deadErrURL])
        XCTAssertEqual(vm.failedRetryableCount, 1)

        // Fix transient error and retry all retryable cards
        let recoveredMedia = ParsedMedia(id: "ok-1", key: "k-ok", title: "恢复成功", platform: "B站", sourceURL: liveErrURL)
        await mockParse.setOutcome(.success(.video(recoveredMedia)), for: liveErrURL)

        await vm.retryAllFailed()

        XCTAssertEqual(vm.readyVideoCount, 1)
        let deadCalls = await mockParse.parseCallCountByURL[deadErrURL]
        let liveCalls = await mockParse.parseCallCountByURL[liveErrURL]
        XCTAssertEqual(deadCalls, 1)
        XCTAssertEqual(liveCalls, 2)
    }

    // MARK: 4. Quality, Episodes, Gallery, Clip & Comments Enqueue Flows

    func testQualitySelectionAndFlagsEnqueue() async throws {
        let mockParse = MockParseService()
        let queue = FakeDownloadQueue()
        let vm = HomeViewModel(parseService: mockParse, downloadQueue: queue, panEngine: FakePanEngine())

        let url = "https://www.bilibili.com/video/BV1GJ411x7h7"
        await vm.submitVideoURLs([url])
        let cardID = try XCTUnwrap(vm.cards.first?.id)

        vm.selectOption(cardID: cardID, optionIndex: 1)
        let customFlags = DownloadFlags(subtitles: true, cover: true, danmaku: true, danmakuFPS: 120, danmakuAreaPercent: 50)
        let record = try await vm.enqueueCard(cardID: cardID, flags: customFlags)

        XCTAssertEqual(record?.optionIndex, 1)
        XCTAssertEqual(record?.optionLabel, "720P 标清")
        XCTAssertEqual(record?.flags, customFlags)
        XCTAssertEqual(vm.cards.first?.enqueuedCount, 1)
    }

    func testEpisodeSwitchSourceAndAutoDownloadPicksTargetResolution() async throws {
        let mockParse = MockParseService()
        let queue = FakeDownloadQueue()
        let vm = HomeViewModel(parseService: mockParse, downloadQueue: queue, panEngine: FakePanEngine())

        try await vm.openEpisodeSheet(forKey: "key-collection")
        XCTAssertEqual(vm.activeEpisodeSheet?.activeSource, "season")
        XCTAssertEqual(vm.activeEpisodeSheet?.entries.count, 2)

        let switchedEntries = [
            EpisodeEntry(index: 0, url: "https://www.bilibili.com/video/BV3000000001", title: "P1 章节", durationSeconds: 100),
            EpisodeEntry(index: 1, url: "https://www.bilibili.com/video/BV3000000002", title: "P2 章节", durationSeconds: 150)
        ]
        await mockParse.setSwitchedEntries(switchedEntries, for: "pages")

        try await vm.switchEpisodeSource(key: "key-collection", source: "pages")
        XCTAssertEqual(vm.activeEpisodeSheet?.activeSource, "pages")
        XCTAssertEqual(vm.activeEpisodeSheet?.entries.count, 2)

        let enqueued = await vm.submitEpisodes(switchedEntries, autoDownload: true, targetMaxResolution: 720)
        XCTAssertEqual(enqueued, 2)

        let tasks = await queue.tasks()
        XCTAssertEqual(tasks.count, 2)
        XCTAssertTrue(tasks.allSatisfy { $0.optionIndex == 1 && $0.optionLabel == "720P 标清" })
    }

    func testGalleryPickedImagesPassesSortedIndicesToQueue() async throws {
        let mockParse = MockParseService()
        let queue = FakeDownloadQueue()
        let url = "https://www.xiaohongshu.com/explore/123"
        let galleryMedia = ParsedMedia(
            id: "gal-1",
            key: "gal-key",
            title: "小红书图文",
            platform: "小红书",
            sourceURL: url,
            options: [
                MediaOption(id: 0, label: "实况照片", container: "jpg", kind: .gallery, gallerySaveLabel: "实况照片"),
                MediaOption(id: 1, label: "图片 + 视频", container: "jpg", kind: .gallery, gallerySaveLabel: "图片 + 视频")
            ],
            gallerySummary: "4 张图片",
            galleryImages: [
                GalleryImageItem(index: 1, thumbnailURL: "", isLivePhoto: true, originalURL: ""),
                GalleryImageItem(index: 2, thumbnailURL: "", isLivePhoto: false, originalURL: ""),
                GalleryImageItem(index: 3, thumbnailURL: "", isLivePhoto: true, originalURL: ""),
                GalleryImageItem(index: 4, thumbnailURL: "", isLivePhoto: false, originalURL: "")
            ]
        )
        await mockParse.setOutcome(.success(.video(galleryMedia)), for: url)

        let vm = HomeViewModel(parseService: mockParse, downloadQueue: queue, panEngine: FakePanEngine())
        await vm.submitVideoURLs([url])
        let cardID = try XCTUnwrap(vm.cards.first?.id)

        vm.updatePickedImages(cardID: cardID, picked: [4, 1])
        vm.selectOption(cardID: cardID, optionIndex: 1)
        let record = try await vm.enqueueCard(cardID: cardID)

        XCTAssertEqual(record?.optionIndex, 1)
        XCTAssertEqual(record?.pickedImageIndices, [1, 4])
    }

    /// Upstream's 13 options of a post with Live Photos, in its order.
    private static let liveOptions: [MediaOption] = {
        let rows = [("图片 + 视频", false), ("图片", false), ("图片 + 视频", true), ("图片", true),
                    ("动态照片", false), ("动态照片", true), ("视频", false),
                    ("图片 + 动态照片", false), ("图片 + 动态照片", true), ("视频 + 动态照片", false), ("视频 + 动态照片", true),
                    ("图片 + 视频 + 动态照片", false), ("图片 + 视频 + 动态照片", true)]
        return rows.enumerated().map {
            MediaOption(id: $0, label: $1.0, container: "jpg", kind: .gallery, gallerySaveLabel: $1.0, isCompressed: $1.1)
        } + [MediaOption(id: 13, label: "仅音频", container: "m4a", kind: .audio)]
    }()

    func testGallerySaveChoiceFindsTheOptionWithExactlyTheseParts() {
        let options = Self.liveOptions
        for (index, option) in options.enumerated() where option.kind == .gallery {
            XCTAssertEqual(GallerySaveChoice(options: options, selected: index).optionIndex(in: options), index)
        }
        var choice = GallerySaveChoice(options: options, selected: 13)
        XCTAssertEqual(choice.optionIndex(in: options), 0, "sound on the card starts with the original pictures")
        choice.isCompressed = true
        choice.parts = [.video]
        XCTAssertEqual(choice.optionIndex(in: options), 6, "a clip has no smaller copy")
        choice.parts = [.video, .motion]
        XCTAssertEqual(choice.optionIndex(in: options), 10)
        choice.parts = []
        XCTAssertNil(choice.optionIndex(in: options))
    }

    func testFormatListShowsOneRowForThePicturesOfAPostWithLivePhotos() {
        func media(live: Bool) -> ParsedMedia {
            ParsedMedia(id: "g", key: "g", title: "t", platform: "", sourceURL: "https://example.invalid", options: Self.liveOptions,
                        galleryImages: [GalleryImageItem(index: 1, thumbnailURL: "", isLivePhoto: live, originalURL: "")])
        }
        XCTAssertEqual(media(live: true).formatRows(selected: 5), [5, 13])
        XCTAssertEqual(media(live: true).formatRows(selected: 13), [0, 13])
        XCTAssertEqual(media(live: false).formatRows(selected: 0).count, 14)
    }

    func testGalleryVideoOnlyNeedsALivePhoto() {
        var choice = GallerySaveChoice(options: Self.liveOptions, selected: 6)
        XCTAssertFalse(choice.canDownload(pictures: 2, clips: 0, isAvailable: true))
        XCTAssertEqual(choice.buttonTitle(pictures: 2, clips: 0, isAvailable: true), "所选图片没有实况视频")
        XCTAssertEqual(choice.buttonTitle(pictures: 2, clips: 1, isAvailable: true), "下载 1 段实况视频")
        choice.parts = [.image]
        XCTAssertTrue(choice.canDownload(pictures: 2, clips: 0, isAvailable: true))
        XCTAssertFalse(choice.canDownload(pictures: 0, clips: 0, isAvailable: true))
    }

    // MARK: 5. A tap on the cover opens the downloaded file

    private struct FileSaver: MediaSaver {
        var missing: Set<String> = []
        private let base = FakeMediaSaver()

        init(missing: Set<String> = []) { self.missing = missing }

        func safeFilename(_ rawTitle: String, maxLength: Int) -> String {
            base.safeFilename(rawTitle, maxLength: maxLength)
        }
        func saveVideo(fileURL: URL, suggestedFilename: String, destination: SaveDestination) async throws -> SavedMediaResult {
            try await base.saveVideo(fileURL: fileURL, suggestedFilename: suggestedFilename, destination: destination)
        }
        func saveGallery(files: [URL], livePhotoPairs: [LivePhotoPairPath], albumTitle: String?) async throws -> SavedMediaResult {
            try await base.saveGallery(files: files, livePhotoPairs: livePhotoPairs, albumTitle: albumTitle)
        }
        func saveExtra(fileURL: URL, category: ExtraFileCategory, filename: String) async throws -> URL { fileURL }
        func resolveAsset(savedURI: String) async -> ResolvedMediaAsset {
            missing.contains(savedURI) ? .missing : await base.resolveAsset(savedURI: savedURI)
        }
    }

    private static let coverLink = "https://www.bilibili.com/video/BV1GJ411x7h7"

    private func lookUpCover(
        tasks: [DownloadTaskRecord] = [],
        history: [HistoryItem] = [],
        hits: [HistoryHit] = [],
        missing: Set<String> = []
    ) async throws -> DownloadedMediaLookup {
        let parse = MockParseService()
        let media = ParsedMedia(id: "m", key: "handle", videoKey: "BiliBili:1", title: "视频",
                                platform: "B站", sourceURL: Self.coverLink, historyHits: hits)
        await parse.setOutcome(.success(.video(media)), for: Self.coverLink)
        let vm = HomeViewModel(parseService: parse, downloadQueue: FakeDownloadQueue(initialTasks: tasks),
                               panEngine: FakePanEngine(), library: FakeLibrary(history: history),
                               mediaSaver: FileSaver(missing: missing))
        await vm.submitVideoURLs([Self.coverLink])
        return await vm.downloadedMedia(cardID: try XCTUnwrap(vm.cards.first?.id))
    }

    private func coverTask(_ status: DownloadStatus, uri: String? = nil, at time: Double = 1,
                           key: String = "BiliBili:1") -> DownloadTaskRecord {
        DownloadTaskRecord(id: UUID().uuidString, title: "视频", platform: "B站", optionLabel: "1080P", status: status,
                           createdAt: Date(timeIntervalSince1970: time), mediaKey: key,
                           sourceURL: Self.coverLink, savedURI: uri)
    }

    func testSavedNoticeKeepsTheQueueTextAndCountsQuickFinishes() {
        let vm = HomeViewModel()
        let start = Date(timeIntervalSince1970: 100)
        func finish(_ text: String, after seconds: Double) {
            vm.announceSaved(.taskCompleted(coverTask(.done, uri: "photos://x"), toastMessage: text), now: start + seconds)
        }
        vm.announceSaved(.taskUpdated(coverTask(.running)), now: start)
        XCTAssertNil(vm.savedNotice)
        finish("✓ 已保存到「文件」App", after: 0)
        XCTAssertEqual(vm.savedNotice?.text, "✓ 已保存到「文件」App")
        finish("✓ 已保存到系统相册", after: 1)
        finish("✓ 已保存到系统相册", after: 3)
        XCTAssertEqual(vm.savedNotice?.text, "✓ 3 个下载都已保存")
        finish("✓ 已保存到系统相册", after: 10)
        XCTAssertEqual(vm.savedNotice?.text, "✓ 已保存到系统相册")
    }

    /// Holds every `enqueue` until released, like a slow database write.
    private actor SlowQueue: DownloadQueue {
        let base = FakeDownloadQueue()
        private var waiting: [CheckedContinuation<Void, Never>] = []
        var waitingCount: Int { waiting.count }

        func release() {
            waiting.forEach { $0.resume() }
            waiting = []
        }
        func tasks() async -> [DownloadTaskRecord] { await base.tasks() }
        func enqueue(media: ParsedMedia, optionIndex: Int, flags: DownloadFlags, clipRange: TimeRangeSeconds?,
                     pickedImageIndices: [Int]?) async throws -> DownloadTaskRecord {
            await withCheckedContinuation { waiting.append($0) }
            return try await base.enqueue(media: media, optionIndex: optionIndex, flags: flags, clipRange: clipRange,
                                          pickedImageIndices: pickedImageIndices)
        }
        func pause(taskID: String, reason: PauseReason) async {}
        func resume(taskID: String, bypassMeteredGuard: Bool) async {}
        func cancel(taskID: String) async {}
        func retry(taskID: String) async {}
        func remove(taskID: String) async {}
        func clearFinished() async {}
        func recoverAfterLaunch() async {}
        func pauseAll(reason: PauseReason) async {}
        func resumeHeldByNetwork() async {}
        func reclaimFromBackground(taskIDs: [String]) async {}
        func waitForStops(until isExpired: @escaping @Sendable () -> Bool) async {}
        func events() async -> AsyncStream<DownloadQueueEvent> { await base.events() }
    }

    func testDownloadAllAndSingleDownloadTogetherAddOneTask() async throws {
        let queue = SlowQueue()
        let vm = HomeViewModel(parseService: MockParseService(), downloadQueue: queue, panEngine: FakePanEngine(),
                               mediaSaver: FileSaver())
        await vm.submitVideoURLs([Self.coverLink])
        let cardID = try XCTUnwrap(vm.cards.first?.id)

        let single = Task { try await vm.enqueueCard(cardID: cardID) }
        while await queue.waitingCount == 0 { await Task.yield() }
        var result = await vm.enqueueAllReady()
        XCTAssertEqual(result, .init(skipped: 1))
        await queue.release()
        _ = try await single.value

        vm.cards.first?.enqueuedTaskIDs = []
        let all = Task { await vm.enqueueAllReady() }
        while await queue.waitingCount == 0 { await Task.yield() }
        let second = try await vm.enqueueCard(cardID: cardID)
        XCTAssertNil(second)
        result = await vm.enqueueAllReady()
        XCTAssertNil(result)
        await queue.release()
        result = await all.value
        XCTAssertEqual(result, .init(enqueued: 1))
        let count = await queue.tasks().count
        XCTAssertEqual(count, 2)
    }

    func testDownloadAllSkipsCardsWithTheirOwnDownload() async throws {
        let queue = FakeDownloadQueue()
        let vm = HomeViewModel(parseService: MockParseService(), downloadQueue: queue, panEngine: FakePanEngine(),
                               mediaSaver: FileSaver(missing: ["photos://gone"]))
        await vm.submitVideoURLs([Self.coverLink, "https://www.bilibili.com/video/BV2"])
        let first = try XCTUnwrap(vm.cards.first)
        let started = try await vm.enqueueCard(cardID: first.id)
        let task = try XCTUnwrap(started)

        var result = await vm.enqueueAllReady()
        XCTAssertEqual(result, .init(enqueued: 1, skipped: 1))
        result = await vm.enqueueAllReady()
        XCTAssertEqual(result, .init(skipped: 2))

        // Cancelled: may be downloaded again.
        await queue.cancel(taskID: task.id)
        result = await vm.enqueueAllReady()
        XCTAssertEqual(result, .init(enqueued: 1, skipped: 1))

        // Finished and cleared from the list: only a file that still exists counts.
        for id in first.enqueuedTaskIDs { await queue.cancel(taskID: id) }
        await queue.clearFinished()
        vm.rememberSavedFile(.taskCompleted(task.updating(status: .done, savedURI: "photos://here"), toastMessage: ""))
        result = await vm.enqueueAllReady()
        XCTAssertEqual(result, .init(skipped: 2))
        first.savedFiles = ["photos://gone": Date()]
        result = await vm.enqueueAllReady()
        XCTAssertEqual(result, .init(enqueued: 1, skipped: 1))

        // "Already in Photos" has no address, but must not lead to a second copy.
        for id in first.enqueuedTaskIDs { await queue.cancel(taskID: id) }
        await queue.clearFinished()
        vm.rememberSavedFile(.taskUpdated(task.updating(status: .done)))
        result = await vm.enqueueAllReady()
        XCTAssertEqual(result, .init(skipped: 2))
    }

    func testCoverBeforeAndDuringDownloadOpensNothing() async throws {
        var result = try await lookUpCover()
        XCTAssertEqual(result, .notReady(started: false))
        for status in [DownloadStatus.queued, .running, .merging, .saving, .paused, .failed] {
            result = try await lookUpCover(tasks: [coverTask(status)])
            XCTAssertEqual(result, .notReady(started: true), "\(status)")
        }
        result = try await lookUpCover(tasks: [coverTask(.cancelled), coverTask(.done, uri: "photos://x", key: "other")])
        XCTAssertEqual(result, .notReady(started: false))
    }

    func testCoverOpensNewestFileThatStillExists() async throws {
        let tasks = [coverTask(.done, uri: "photos://old", at: 1), coverTask(.done, uri: "file:///new.m4a", at: 2)]
        var result = try await lookUpCover(tasks: tasks)
        XCTAssertEqual(result, .found(.localFile(URL(fileURLWithPath: "/new.m4a"))))
        result = try await lookUpCover(tasks: tasks, missing: ["file:///new.m4a"])
        XCTAssertEqual(result, .found(.photoLibrary(localIdentifier: "old")))
        result = try await lookUpCover(tasks: tasks, missing: ["file:///new.m4a", "photos://old"])
        XCTAssertEqual(result, .missing)
        // Downloading again: the copy already there still plays.
        result = try await lookUpCover(tasks: [coverTask(.running, at: 3)] + tasks)
        XCTAssertEqual(result, .found(.localFile(URL(fileURLWithPath: "/new.m4a"))))
    }

    func testCoverUsesHistoryOfTheSameVideoOnly() async throws {
        var result = try await lookUpCover(hits: [HistoryHit(quality: "1080P", uri: "photos://hit", timestamp: 1)])
        XCTAssertEqual(result, .found(.photoLibrary(localIdentifier: "hit")))
        // Another video of the same post can have the same link and title.
        let other = HistoryItem(id: 7, title: "视频", platform: "B站", sourceURL: Self.coverLink,
                                savedURI: "photos://other", sizeBytes: 1)
        result = try await lookUpCover(tasks: [coverTask(.done, uri: "photos://other", key: "BiliBili:2")], history: [other])
        XCTAssertEqual(result, .notReady(started: false))
    }

    func testCoverStillOpensAfterTheTaskListIsCleared() async throws {
        let queue = FakeDownloadQueue()
        let vm = HomeViewModel(parseService: MockParseService(), downloadQueue: queue, panEngine: FakePanEngine(),
                               mediaSaver: FileSaver())
        await vm.submitVideoURLs([Self.coverLink])
        let cardID = try XCTUnwrap(vm.cards.first?.id)
        let task = try await vm.enqueueCard(cardID: cardID)
        let record = try XCTUnwrap(task)
        let done = record.updating(status: .done, savedURI: "photos://mine")
        vm.rememberSavedFile(.taskCompleted(coverTask(.done, uri: "photos://other"), toastMessage: ""))
        XCTAssertEqual(vm.cards.first?.wasDownloaded, false, "No play sign for another video")
        vm.rememberSavedFile(.taskCompleted(done, toastMessage: ""))
        XCTAssertEqual(vm.cards.first?.wasDownloaded, true)
        await queue.cancel(taskID: record.id)
        await queue.clearFinished()
        let left = await queue.tasks()
        XCTAssertTrue(left.isEmpty)
        let result = await vm.downloadedMedia(cardID: cardID)
        XCTAssertEqual(result, .found(.photoLibrary(localIdentifier: "mine")))
    }

    func testCoverFindsTaskEnqueuedFromCardWithoutVideoKey() async throws {
        let queue = FakeDownloadQueue()
        let vm = HomeViewModel(parseService: MockParseService(), downloadQueue: queue, panEngine: FakePanEngine(),
                               mediaSaver: FileSaver())
        await vm.submitVideoURLs([Self.coverLink])
        let cardID = try XCTUnwrap(vm.cards.first?.id)
        _ = try await vm.enqueueCard(cardID: cardID)
        let result = await vm.downloadedMedia(cardID: cardID)
        XCTAssertEqual(result, .notReady(started: true))
    }

    func testClipRangeValidationAndEnqueueStoresClipRange() async throws {
        // Pure validator checks
        XCTAssertNotNil(ClipRangeValidator.validate(start: 30, end: 30, totalDuration: 120))
        XCTAssertNotNil(ClipRangeValidator.validate(start: 10, end: 130, totalDuration: 120))
        XCTAssertNil(ClipRangeValidator.validate(start: 15, end: 75, totalDuration: 120))

        let queue = FakeDownloadQueue()
        let vm = HomeViewModel(parseService: MockParseService(), downloadQueue: queue, panEngine: FakePanEngine())
        await vm.submitVideoURLs(["https://www.bilibili.com/video/BV1GJ411x7h7"])
        let cardID = try XCTUnwrap(vm.cards.first?.id)

        let clip = TimeRangeSeconds(start: 15, end: 75)
        let record = try await vm.enqueueCard(cardID: cardID, clipRange: clip)

        XCTAssertEqual(record?.clipRange, clip)
        XCTAssertEqual(vm.cards.first?.lastClipRange, clip)
    }

    func testCommentsExportStreamsProgressAndSupportsStop() async throws {
        let mockParse = MockParseService()
        await mockParse.setCommentProgressSteps([
            CommentProgress(stage: "正在抓取主评论…", fetchedMain: 40, fetchedSub: 0, fetchedPictures: 0),
            CommentProgress(stage: "正在抓取楼中楼…", fetchedMain: 80, fetchedSub: 60, fetchedPictures: 2)
        ])

        let vm = HomeViewModel(parseService: mockParse, downloadQueue: FakeDownloadQueue(), panEngine: FakePanEngine())
        await vm.submitVideoURLs(["https://www.bilibili.com/video/BV1GJ411x7h7"])
        let cardID = try XCTUnwrap(vm.cards.first?.id)

        vm.openComments(cardID: cardID)
        await vm.startCommentsExport(for: cardID, options: CommentFetchOptions(maxMainComments: 100, exportHTML: true, exportCSV: true))

        XCTAssertFalse(vm.isFetchingComments)
        XCTAssertNil(vm.commentError)
        XCTAssertEqual(vm.commentResult?.mainCount, 80)
        XCTAssertEqual(vm.commentResult?.subCount, 120)
        XCTAssertEqual(vm.commentProgress?.fetchedMain, 80)

        // Verify stopCommentsExport cancels an active comment job
        await mockParse.setCommentProgressSteps(
            [
                CommentProgress(stage: "正在抓取…", fetchedMain: 10),
                CommentProgress(stage: "正在抓取…", fetchedMain: 20),
                CommentProgress(stage: "正在抓取…", fetchedMain: 30)
            ],
            delayNanoseconds: 60_000_000
        )

        let exportTask = Task {
            await vm.startCommentsExport(for: cardID)
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        await vm.stopCommentsExport()
        await exportTask.value

        let cancelledJobs = await mockParse.cancelledCommentJobIDs
        XCTAssertEqual(cancelledJobs.count, 1)
        XCTAssertEqual(vm.commentResult?.stoppedEarly, true)
    }

    // MARK: 5. Unified Tasks, Per-Row Identity, 4 Hz Ticker & Finishing Guard

    func testTasksReloadPreservesRowObjectIdentityAndFiltersCorrectly() async {
        let runningVideo = DownloadTaskRecord(
            id: "v-run",
            title: "运行中视频",
            platform: "B站",
            optionLabel: "1080P",
            status: .running
        )
        let doneVideo = DownloadTaskRecord(
            id: "v-done",
            title: "已完成视频",
            platform: "YouTube",
            optionLabel: "4K",
            status: .done,
            savedURI: "file:///tmp/done.mp4"
        )
        let runningPan = PanTask(
            id: "p-run",
            provider: .quark,
            name: "素材包.zip",
            status: .running,
            downloadedBytes: 500,
            totalBytes: 1000
        )

        let vm = TasksViewModel(
            downloadQueue: FakeDownloadQueue(initialTasks: [runningVideo, doneVideo]),
            progressStore: FakeProgressStore(),
            panEngine: FakePanEngine(initialTasks: [runningPan]),
            netGuard: FakeNetGuard()
        )

        await vm.reload()
        XCTAssertEqual(vm.rows.count, 3)
        let originalRunningRow = vm.rows.first { $0.id == "video:v-run" }
        let originalDoneRow = vm.rows.first { $0.id == "video:v-done" }

        // Reload again: unchanged rows must keep the exact same TaskRowModel reference (no redraw of untouched rows)
        await vm.reload()
        XCTAssertTrue(vm.rows.first { $0.id == "video:v-run" } === originalRunningRow)
        XCTAssertTrue(vm.rows.first { $0.id == "video:v-done" } === originalDoneRow)

        vm.filter = .active
        XCTAssertEqual(vm.filteredRows.count, 2)

        vm.filter = .finished
        XCTAssertEqual(vm.filteredRows.count, 1)
        XCTAssertEqual(vm.filteredRows.first?.id, "video:v-done")
        XCTAssertEqual(vm.filteredRows.first?.shareFileURL?.lastPathComponent, "done.mp4")
    }

    func testFinishingTaskCannotBeCancelled() async {
        let finishingVideo = DownloadTaskRecord(
            id: "v-finishing",
            title: "正在收尾的视频",
            platform: "B站",
            optionLabel: "1080P",
            status: .finishing
        )
        let queue = FakeDownloadQueue(initialTasks: [finishingVideo])
        let vm = TasksViewModel(
            downloadQueue: queue,
            progressStore: FakeProgressStore(),
            panEngine: FakePanEngine(),
            netGuard: FakeNetGuard()
        )

        await vm.reload()
        let row = try! XCTUnwrap(vm.rows.first)
        XCTAssertFalse(row.isCancellable)
        XCTAssertTrue(row.isFinishing)
        XCTAssertTrue(row.isIndeterminate)

        await vm.cancel(row: row)
        let remaining = await queue.tasks()
        XCTAssertEqual(remaining.first?.status, .finishing)
    }

    func testMergingRowShowsDeterminateProgressPercentageAndPreservesDownloadedBytes() async {
        let totalBytes: Int64 = 2_760_000_000
        let runningRecord = DownloadTaskRecord(
            id: "v-merge",
            title: "2小时 4K B站视频",
            platform: "B站",
            optionLabel: "4K HDR",
            status: .running,
            downloadedBytes: totalBytes,
            totalBytes: totalBytes
        )
        let mergingRecord = runningRecord.updating(
            status: .merging,
            downloadedBytes: totalBytes,
            totalBytes: totalBytes
        )

        let row = TaskRowModel(record: runningRecord)
        row.update(from: mergingRecord)

        XCTAssertFalse(row.isIndeterminate, ".merging row must use determinate linear progress bar")
        XCTAssertEqual(row.fractionCompleted, 0, accuracy: 0.0001)
        XCTAssertEqual(row.downloadedBytes, totalBytes)
        XCTAssertEqual(row.totalBytes, totalBytes)

        row.apply(progress: TaskProgress(
            taskID: "video:v-merge",
            fractionCompleted: 0.42,
            downloadedBytes: totalBytes,
            totalBytes: totalBytes,
            speedBytesPerSecond: 0,
            stageLabel: "合并音视频"
        ))

        let view = TaskRowView(
            row: row,
            onPause: {},
            onResume: {},
            onCancel: {},
            onRetry: {},
            onRemove: {},
            onOpen: {}
        )
        XCTAssertEqual(view.primaryStatusLine, "合并音视频 42%")
        XCTAssertEqual(view.metricsLine, "\(HomeFormatting.bytes(totalBytes)) / \(HomeFormatting.bytes(totalBytes))")
        XCTAssertFalse(view.metricsLine.contains("0 B"), "Merge metrics must keep downloaded bytes instead of showing 0 B")

        // Even if a stray progress update reports 0 downloadedBytes, never regress back to 0 B.
        row.apply(progress: TaskProgress(
            taskID: "video:v-merge",
            fractionCompleted: 0.65,
            downloadedBytes: 0,
            totalBytes: nil,
            speedBytesPerSecond: 0,
            stageLabel: "合并音视频"
        ))
        XCTAssertEqual(row.downloadedBytes, totalBytes)
        XCTAssertEqual(view.primaryStatusLine, "合并音视频 65%")
        XCTAssertFalse(view.metricsLine.contains("0 B"))

        // Subsequent record reload during `.merging` must not clobber merge fraction back to 100%.
        row.update(from: mergingRecord)
        XCTAssertEqual(row.fractionCompleted, 0.65, accuracy: 0.0001)

        // `.saving` and `.finishing` remain indeterminate.
        let savingRow = TaskRowModel(record: mergingRecord.updating(status: .saving))
        let finishingRow = TaskRowModel(record: mergingRecord.updating(status: .finishing))
        XCTAssertTrue(savingRow.isIndeterminate)
        XCTAssertTrue(finishingRow.isIndeterminate)
    }

    func testProgressTickerAppliesDirtySnapshotsAtThrottledRateAndStopsCleanly() async {
        let video1 = DownloadTaskRecord(id: "v1", title: "任务1", platform: "B站", optionLabel: "1080P", status: .running)
        let video2 = DownloadTaskRecord(id: "v2", title: "任务2", platform: "B站", optionLabel: "720P", status: .running)
        let progressStore = FakeProgressStore()

        // Default ticker interval is strictly 250ms (4 Hz)
        XCTAssertEqual(TasksViewModel.defaultTickIntervalNanoseconds, 250_000_000)

        let vm = TasksViewModel(
            downloadQueue: FakeDownloadQueue(initialTasks: [video1, video2]),
            progressStore: progressStore,
            panEngine: FakePanEngine(),
            netGuard: FakeNetGuard(),
            tickIntervalNanoseconds: 60_000_000
        )

        await vm.reload()
        vm.startProgressTicker()

        // Burst 20 progress updates into ProgressStore; only the latest value for v1 should be consumed per tick, leaving v2 untouched.
        for i in 1...20 {
            await progressStore.update(
                TaskProgress(
                    taskID: "video:v1",
                    fractionCompleted: Double(i) / 20.0,
                    downloadedBytes: Int64(i * 1000),
                    totalBytes: 20_000,
                    speedBytesPerSecond: 4096,
                    stageLabel: "下载中"
                )
            )
        }

        try? await Task.sleep(nanoseconds: 140_000_000)
        vm.stopProgressTicker()

        let tickCountAfterStop = vm.progressTickCount
        XCTAssertGreaterThanOrEqual(tickCountAfterStop, 1)
        XCTAssertLessThanOrEqual(tickCountAfterStop, 4)

        let row1 = vm.rows.first { $0.rawTaskID == "v1" }
        let row2 = vm.rows.first { $0.rawTaskID == "v2" }
        XCTAssertEqual(row1?.fractionCompleted ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(row1?.speedBytesPerSecond, 4096)
        XCTAssertEqual(row2?.fractionCompleted ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 4096)

        // Confirm ticker stays stopped
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(vm.progressTickCount, tickCountAfterStop)
    }

    func testBackgroundDownloadingRowIsActivePausableDeterminateAndPolledAtFourHz() async throws {
        let bgVideo = DownloadTaskRecord(
            id: "v-bg",
            title: "后台下载中的 4K 视频",
            platform: "B站",
            optionLabel: "4K",
            status: .backgroundDownloading,
            downloadedBytes: 500_000_000,
            totalBytes: 2_000_000_000
        )
        let queue = FakeDownloadQueue(initialTasks: [bgVideo])
        let progressStore = FakeProgressStore()
        let vm = TasksViewModel(
            downloadQueue: queue,
            progressStore: progressStore,
            panEngine: FakePanEngine(),
            netGuard: FakeNetGuard(),
            tickIntervalNanoseconds: 60_000_000
        )

        await vm.reload()
        let row = try XCTUnwrap(vm.rows.first(where: { $0.rawTaskID == "v-bg" }))

        XCTAssertTrue(row.isActive, ".backgroundDownloading row must be active")
        XCTAssertFalse(row.isPaused, ".backgroundDownloading row must not appear paused")
        XCTAssertTrue(row.isPausable, ".backgroundDownloading row must be pausable")
        XCTAssertTrue(row.isCancellable, ".backgroundDownloading row must be cancellable")
        XCTAssertFalse(row.isIndeterminate, ".backgroundDownloading row must use determinate linear progress")
        XCTAssertEqual(row.statusLabel, "后台下载中")
        XCTAssertEqual(vm.activeCount, 1)
        XCTAssertTrue(vm.canPauseAll)

        vm.filter = .active
        XCTAssertEqual(vm.filteredRows.map(\.rawTaskID), ["v-bg"])

        vm.startProgressTicker()
        await progressStore.update(
            TaskProgress(
                taskID: "video:v-bg",
                fractionCompleted: 0.65,
                downloadedBytes: 1_300_000_000,
                totalBytes: 2_000_000_000,
                speedBytesPerSecond: 0,
                stageLabel: "后台下载中"
            )
        )
        try? await Task.sleep(nanoseconds: 140_000_000)
        vm.stopProgressTicker()

        XCTAssertGreaterThanOrEqual(vm.progressTickCount, 1)
        XCTAssertEqual(row.fractionCompleted, 0.65, accuracy: 0.001)
        XCTAssertEqual(row.downloadedBytes, 1_300_000_000)

        await vm.pause(row: row)
        XCTAssertTrue(row.isPaused)
        XCTAssertFalse(row.isActive)
        XCTAssertFalse(row.isPausable)
    }

    // MARK: 6. Metered Network Guard Interaction

    func testMeteredNetworkGuardPausesTasksPromptsAndResumesOnAllowCellularOrWiFi() async {
        let video = DownloadTaskRecord(
            id: "v-cell",
            title: "大文件视频",
            platform: "B站",
            optionLabel: "4K",
            status: .running,
            downloadedBytes: 200_000_000,
            totalBytes: 1_000_000_000
        )
        let pan = PanTask(
            id: "p-cell",
            provider: .baidu,
            name: "电影.mkv",
            status: .running,
            downloadedBytes: 100_000_000,
            totalBytes: 500_000_000
        )

        let queue = FakeDownloadQueue(initialTasks: [video])
        let panEngine = FakePanEngine(initialTasks: [pan])
        let netGuard = ControllableNetGuard(policy: .ask, state: .wifi)

        let vm = TasksViewModel(
            downloadQueue: queue,
            progressStore: FakeProgressStore(),
            panEngine: panEngine,
            netGuard: netGuard
        )

        await vm.reload()
        XCTAssertEqual(vm.activeCount, 2)
        XCTAssertFalse(vm.isMeteredPromptPresented)

        // Switch to cellular under `.ask` policy -> pauses both video and pan tasks and presents prompt
        await netGuard.pushState(.cellular)
        await vm.handleNetworkStateChange(.cellular)

        XCTAssertTrue(vm.isMeteredPromptPresented)
        XCTAssertEqual(vm.activeCount, 0)
        XCTAssertEqual(vm.heldByNetworkCount, 1)
        XCTAssertEqual(vm.remainingBytesForHeldTasks, 1_200_000_000)

        // Choosing "等连上 Wi-Fi" dismisses prompt without resuming tasks
        await vm.waitForWiFi()
        XCTAssertFalse(vm.isMeteredPromptPresented)
        XCTAssertEqual(vm.activeCount, 0)

        // Attempting to resume a held row while still blocked under `.ask` re-opens the metered prompt
        if let heldRow = vm.rows.first(where: { $0.rawTaskID == "v-cell" }) {
            await vm.resume(row: heldRow)
            XCTAssertTrue(vm.isMeteredPromptPresented)
        } else {
            XCTFail("Expected held video row")
        }

        // Choosing "继续用流量下载" switches policy to `.allow`, resumes video + pan tasks, and closes prompt
        await vm.allowCellularAndResumeAll()
        let updatedPolicy = await netGuard.policy
        XCTAssertEqual(updatedPolicy, .allow)
        XCTAssertFalse(vm.isMeteredPromptPresented)
        XCTAssertEqual(vm.activeCount, 2)
    }

    func testTasksViewModelDoesNotRepromptAfterWaitForWiFiOrOnWiFiVariants() async {
        let video = DownloadTaskRecord(
            id: "v-decline-vm",
            title: "蜂窝拒绝记忆测试",
            platform: "B站",
            optionLabel: "1080P",
            status: .running,
            downloadedBytes: 100_000_000,
            totalBytes: 400_000_000
        )
        let queue = FakeDownloadQueue(initialTasks: [video])
        let netGuard = LiveNetGuard(policy: .ask, initialState: .wifi, startMonitor: false, consentForgetDelaySeconds: 60.0)
        let vm = TasksViewModel(
            downloadQueue: queue,
            progressStore: FakeProgressStore(),
            panEngine: FakePanEngine(),
            netGuard: netGuard
        )

        await vm.reload()

        // Expensive/constrained Wi-Fi with cellular available stays `.wifi` and never prompts.
        await netGuard.simulatePathSnapshot(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFi: true,
            availableInterfaceTypes: [.wifi, .cellular],
            isExpensive: true,
            isConstrained: true
        ))
        await vm.handleNetworkStateChange(await netGuard.currentState())
        XCTAssertFalse(vm.isMeteredPromptPresented)
        XCTAssertEqual(vm.activeCount, 1)

        // Cellular-only pauses and prompts once (non-forced).
        await netGuard.simulatePathSnapshot(NetworkPathSnapshot(
            isSatisfied: true,
            usesCellular: true,
            availableInterfaceTypes: [.cellular],
            isExpensive: true
        ))
        await vm.handleNetworkStateChange(.cellular)
        XCTAssertTrue(vm.isMeteredPromptPresented)
        XCTAssertFalse(vm.isMeteredPromptForced)

        // User chooses "等连上 Wi-Fi" -> dismissed and remembered.
        await vm.waitForWiFi()
        XCTAssertFalse(vm.isMeteredPromptPresented)

        // Re-subscribing / re-emitting cellular state (e.g. re-opening TasksView) does NOT re-prompt.
        await vm.handleNetworkStateChange(.cellular)
        XCTAssertFalse(vm.isMeteredPromptPresented)

        // Explicitly tapping Resume on the held row while on cellular prompts with `isMeteredPromptForced == true`.
        if let heldRow = vm.rows.first(where: { $0.rawTaskID == "v-decline-vm" }) {
            await vm.resume(row: heldRow)
            XCTAssertTrue(vm.isMeteredPromptPresented)
            XCTAssertTrue(vm.isMeteredPromptForced)
        } else {
            XCTFail("Expected held video row")
        }
    }

    func testDownloadOptionsPopoverAreaIncludes10PercentAndPersistsFlagsAsynchronously() async {
        let percentages = DownloadOptionsPopover.areaOptions.map(\.0)
        XCTAssertEqual(percentages, [10, 25, 50, 75, 100])

        let store = FakePreferencesStore(initial: AppPreferences(
            nickname: "Maple",
            themeRawValue: "dark",
            connectionsPerFile: 12,
            defaultDownloadFlags: DownloadFlags(subtitles: true, cover: false, danmaku: false)
        ))

        let updatedFlags = DownloadFlags(
            subtitles: false,
            cover: true,
            danmaku: true,
            uploadToCloud: true,
            danmakuFPS: 120,
            danmakuAreaPercent: 10
        )
        await DownloadOptionsPopover.persistDownloadFlags(updatedFlags, to: store)

        let saved = await store.load()
        XCTAssertEqual(saved.nickname, "Maple")
        XCTAssertEqual(saved.themeRawValue, "dark")
        XCTAssertEqual(saved.connectionsPerFile, 12)
        XCTAssertFalse(saved.defaultDownloadFlags.subtitles)
        XCTAssertTrue(saved.defaultDownloadFlags.cover)
        XCTAssertTrue(saved.defaultDownloadFlags.danmaku)
        XCTAssertFalse(saved.defaultDownloadFlags.uploadToCloud)
        XCTAssertEqual(saved.defaultDownloadFlags.danmakuFPS, 120)
        XCTAssertEqual(saved.defaultDownloadFlags.danmakuAreaPercent, 10)
    }
}
