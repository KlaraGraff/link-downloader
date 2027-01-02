import CoreKit
import XCTest
@testable import LinkDownloader

/// Parses only when the test lets it. Every link of one site waits in one line.
private actor FlowParseService: ParseService, ParseFlowService {
    private let base = FakeParseService()
    private(set) var parsed: [String] = []
    private(set) var cancelled: [String] = []
    private(set) var tried: [[String]] = []
    private var errors: [String: ParseErrorInfo] = [:]
    private var held: [String: CheckedContinuation<Void, Never>] = [:]
    private var holds: Set<String> = []
    private var atHand: Set<String> = []

    func setError(_ error: ParseErrorInfo?, for url: String) { errors[url] = error }
    func hold(_ url: String) { holds.insert(url) }
    func setAtHand(_ urls: Set<String>) { atHand = urls }
    func release(_ url: String) {
        holds.remove(url)
        held.removeValue(forKey: url)?.resume()
    }

    func planBatch(urls: [String]) async -> [ParsePlace] {
        urls.map { ParsePlace(line: urls.count > 1 && !$0.contains("other") ? "douyin.com" : "", many: urls.count, site: $0.contains("other") ? "other.com" : "douyin.com") }
    }
    func parseTurn(url: String, place: ParsePlace, busy: Int) async -> Double { busy > 0 ? 1 : 0 }
    func tryParsingNow(urls: [String], resuming: [String]) async { tried.append(resuming) }
    func networkMoved() async {}
    func urlsAtHand(_ urls: [String]) async -> Set<String> { atHand.intersection(urls) }
    func humanCheckPage(site: String, url: String, page: String) async -> HumanCheckPage { .init(page: url, script: "") }
    func humanCheckPassed(site: String, page: String, cookies: [String: [String: String]]) async throws {}
    func parseOutcome(
        url: String, probeCollection: Bool, cardID: String, more: Bool, onNote: @escaping @Sendable (String) -> Bool
    ) async throws -> ParseOutcome {
        parsed.append(url)
        let error = errors[url] // as the site answers, before a later change
        if holds.contains(url) { await withCheckedContinuation { held[url] = $0 } }
        if let error { throw error }
        return .video(try await base.parse(url: url))
    }

    func unwrapLinks(in text: String) async -> String { text }
    func extractURLs(from text: String) async -> [String] { [text] }
    func noLinkReason(for text: String) async -> String? { nil }
    func needsQueue(url: String) async -> Bool { false }
    func parse(url: String) async throws -> ParsedMedia { try await base.parse(url: url) }
    func parseOutcome(
        url: String, probeCollection: Bool, cardID: String, onNote: @escaping @Sendable (String) -> Bool
    ) async throws -> ParseOutcome {
        try await parseOutcome(url: url, probeCollection: probeCollection, cardID: cardID, more: false, onNote: onNote)
    }
    func cancel(cardID: String) async { cancelled.append(cardID) }
    func collectionEntries(key: String) async throws -> PlaylistSheet { try await base.collectionEntries(key: key) }
    func collectionSwitch(key: String, source: String) async throws -> [EpisodeEntry] { [] }
    func biliFavorites() async throws -> PlaylistSheet { try await base.biliFavorites() }
    func downloadCover(mediaKey: String, outputDirectory: URL) async throws -> URL { outputDirectory }
    func fetchComments(
        url: String, options: CommentFetchOptions, outputRoot: URL, jobID: String,
        onProgress: @escaping @Sendable (CommentProgress) -> Void
    ) async throws -> CommentFetchResult {
        try await base.fetchComments(url: url, options: options, outputRoot: outputRoot, jobID: jobID, onProgress: onProgress)
    }
    func cancelComments(jobID: String) async {}
}

@MainActor
final class ParseFlowTests: XCTestCase {
    private let urls = (1...4).map { "https://v.douyin.com/\($0)/" }
    private let gate: ParseErrorInfo = {
        var info = ParseErrorInfo(title: "抖音要求人机验证", body: "", action: .verify, site: "douyin.com")
        info.stop = 2
        info.page = "https://www.douyin.com/check"
        return info
    }()

    private func names(_ cards: [HomeResultCard]) -> [String] {
        cards.map { card in
            switch card.state {
            case .parsing: return "parsing"
            case .video: return "video"
            case .playlist: return "list"
            case .error: return "error"
            case .paused: return "paused"
            }
        }
    }

    private func wait(for what: String, _ isDone: () async -> Bool) async {
        for _ in 0..<400 {
            if await isDone() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out: \(what)")
    }

    func testOneHumanCheckStopsTheLineAndPassingItContinuesAll() async {
        let service = FlowParseService()
        let viewModel = HomeViewModel(parseService: service)
        await service.setError(gate, for: urls[0])
        await viewModel.submitVideoURLs(urls)

        XCTAssertEqual(names(viewModel.cards), ["error", "paused", "paused", "paused"])
        var parsed = await service.parsed
        XCTAssertEqual(parsed, [urls[0]], "the others were not sent")
        XCTAssertEqual(viewModel.parseNotice, "抖音要求人机验证，剩下的 3 个先停着")
        XCTAssertEqual(viewModel.cards.stopped?.page, gate.page)
        XCTAssertFalse(viewModel.isProcessingInput)

        await service.setError(nil, for: urls[0])
        await viewModel.humanCheckPassed(site: "douyin.com")
        XCTAssertEqual(names(viewModel.cards), ["video", "video", "video", "video"])
        XCTAssertNil(viewModel.cards.stopped)
        parsed = await service.parsed
        XCTAssertEqual(parsed, [urls[0]] + urls)
    }

    func testLinksAtHandAreNotStopped() async {
        let service = FlowParseService()
        let viewModel = HomeViewModel(parseService: service)
        await service.setError(gate, for: urls[0])
        await service.setAtHand([urls[2]])
        await viewModel.submitVideoURLs(urls)
        XCTAssertEqual(names(viewModel.cards), ["error", "paused", "video", "paused"])
    }

    func testAPausedRunIgnoresItsLateAnswerAndCanGoOn() async {
        let service = FlowParseService()
        let viewModel = HomeViewModel(parseService: service)
        await service.hold(urls[0])
        let batch = Task { await viewModel.submitVideoURLs(urls) }
        await wait(for: "the first request") { await service.parsed == [urls[0]] }
        XCTAssertEqual(viewModel.queuedCount, 3)

        viewModel.pauseParsing()
        XCTAssertEqual(names(viewModel.cards), ["paused", "paused", "paused", "paused"])
        await service.release(urls[0])
        await batch.value
        XCTAssertEqual(names(viewModel.cards), ["paused", "paused", "paused", "paused"])
        await wait(for: "the cancel") { await service.cancelled.count == 4 }

        await viewModel.resumeParsing()
        XCTAssertEqual(names(viewModel.cards), ["video", "video", "video", "video"])
        let tried = await service.tried
        XCTAssertEqual(tried, [urls])
    }

    func testAnAnswerFromBeforeTheCheckWasPassedIsAskedAgain() async {
        let service = FlowParseService()
        let viewModel = HomeViewModel(parseService: service)
        await service.setError(gate, for: urls[0])
        await service.hold(urls[0])
        let batch = Task { await viewModel.submitVideoURLs(urls) }
        await wait(for: "the first request") { await service.parsed.count == 1 }
        await viewModel.humanCheckPassed(site: "douyin.com")
        await service.setError(nil, for: urls[0])
        await service.release(urls[0])
        await batch.value
        await wait(for: "the second request") { names(viewModel.cards) == ["video", "video", "video", "video"] }
    }

    func testChosenEpisodesDownloadOnceTheyGoOn() async {
        let service = FlowParseService()
        let queue = FakeDownloadQueue()
        let viewModel = HomeViewModel(parseService: service, downloadQueue: queue)
        await service.setError(gate, for: urls[1])
        let episodes = urls.enumerated().map { EpisodeEntry(index: $0, url: $1, title: "t", durationSeconds: 1) }
        let first = await viewModel.submitEpisodes(episodes, autoDownload: true, targetMaxResolution: 720)
        XCTAssertEqual(first, 1)
        await service.setError(nil, for: urls[1])
        await viewModel.humanCheckPassed(site: "douyin.com")
        XCTAssertEqual(viewModel.cards.map(\.enqueuedCount), [1, 1, 1, 1])
        XCTAssertEqual(Set(viewModel.cards.map(\.selectedOptionIndex)), [1])
    }

    func testPausingStopsParsesThatRunTogether() async {
        let urls = (1...4).map { "https://other.com/\($0)/" }
        let service = FlowParseService()
        let viewModel = HomeViewModel(parseService: service)
        for url in urls { await service.hold(url) }
        let batch = Task { await viewModel.submitVideoURLs(urls) }
        await wait(for: "three requests") { await service.parsed.count == 3 }
        viewModel.pauseParsing()
        for url in urls { await service.release(url) }
        await batch.value
        XCTAssertEqual(names(viewModel.cards), ["paused", "paused", "paused", "paused"])
        let parsed = await service.parsed
        XCTAssertEqual(parsed.count, 3, "the waiting one was not sent")
    }

    func testRemovingCardsEmptiesTheLine() async {
        let service = FlowParseService()
        let viewModel = HomeViewModel(parseService: service)
        await service.hold(urls[0])
        let batch = Task { await viewModel.submitVideoURLs(urls) }
        await wait(for: "the first request") { await service.parsed.count == 1 }
        await viewModel.clearAllCards()
        await service.release(urls[0])
        await batch.value
        let parsed = await service.parsed
        XCTAssertEqual(parsed, [urls[0]])
        XCTAssertTrue(viewModel.cards.isEmpty)
    }

    func testComingBackToTheSameNetworkCountsAsAChange() {
        var route = NetworkRoute()
        XCTAssertEqual([nil, "wifi", "wifi", nil, "wifi", "cell"].map { route.moved(to: $0) }, [false, false, false, false, true, true])
    }

    func testTooManyRequestsStopsAfterTwoInARow() async {
        let service = FlowParseService()
        let viewModel = HomeViewModel(parseService: service)
        var busy = ParseErrorInfo(title: "解析得太频繁，过一会儿再试", body: "")
        busy.stop = 1
        await service.setError(busy, for: urls[0])
        await service.setError(busy, for: urls[2])
        await viewModel.submitVideoURLs(urls)
        XCTAssertEqual(names(viewModel.cards), ["error", "video", "error", "video"], "one success in between starts over")

        await viewModel.clearAllCards()
        await service.setError(busy, for: urls[1])
        await viewModel.submitVideoURLs(urls)
        XCTAssertEqual(names(viewModel.cards), ["error", "error", "paused", "paused"])
        XCTAssertEqual(viewModel.parseNotice, "解析得太频繁：剩下的 2 个先停着，过几分钟再点「继续解析」")
        viewModel.pauseParsing()
        XCTAssertEqual(viewModel.cards.toContinue(busy: "douyin.com").count, 2)
    }

    func testTheCheckIsPassedOnlyAfterItWasSeenAndGoneTwice() {
        var watch = HumanCheckWatch()
        XCTAssertEqual([false, false, false].map { watch.look($0) }, [false, false, false])
        XCTAssertEqual([true, false, true, false, false].map { watch.look($0) }, [false, false, false, false, true])
    }

    func testVisitorCookiesNeverReplaceASavedLogin() {
        let vimeo = HumanCheck(site: "vimeo.com", url: "", page: "")
        XCTAssertNil(vimeo.loginToSave(["vimeo.com": ["cf_clearance": "1"]], before: []))
        XCTAssertNil(vimeo.loginToSave(["vimeo.com": ["vimeo": "old"]], before: ["old"]))
        XCTAssertNotNil(vimeo.loginToSave(["vimeo.com": ["vimeo": "new"]], before: ["old"]))
        let douyin = HumanCheck(site: "douyin.com", url: "", page: "")
        let found = ["douyin.com": ["sessionid": "a"], "snssdk.com": ["ttwid": "b"]]
        XCTAssertEqual(douyin.loginToSave(found, before: []), ["douyin.com": ["sessionid": "a"]])
        XCTAssertNil(HumanCheck(site: "kuaishou.com", url: "", page: "").loginToSave(["kuaishou.com": ["did": "1"]], before: []))
        XCTAssertNotNil(HumanCheck(site: "example.com", url: "", page: "").loginToSave(["example.com": ["cf_clearance": "1"]], before: []))
        XCTAssertFalse(HumanCheck.isOffered(site: "bilibili.com"))
    }

    func testOnlyCookiesOfTheCheckedSiteAreTaken() throws {
        let check = HumanCheck(site: "com.vn", url: "", page: "") // Python's key for a name ending that many sites share
        let page = try XCTUnwrap(URL(string: "https://www.other.com.vn/v"))
        let scope = check.scope(page: page, browserSites: ["shop.com.vn", "other.com.vn"])
        XCTAssertEqual(scope?.site, "other.com.vn")
        XCTAssertEqual(scope?.domains, ["other.com.vn"])
        XCTAssertNil(check.scope(page: page, browserSites: ["shop.com.vn"]))
    }
}
