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

    func setError(_ error: ParseErrorInfo?, for url: String) { errors[url] = error }
    func hold(_ url: String) { holds.insert(url) }
    func release(_ url: String) {
        holds.remove(url)
        held.removeValue(forKey: url)?.resume()
    }

    func planBatch(urls: [String]) async -> [ParsePlace] {
        urls.map { ParsePlace(line: urls.count > 1 && !$0.contains("other") ? "douyin.com" : "", many: urls.count, site: $0.contains("other") ? "other.com" : "douyin.com") }
    }
    func parseTurn(url: String, place: ParsePlace, busy: Int) async -> Double { busy > 0 ? 1 : 0 }
    func tryParsingNow(urls: [String], resuming: [String]) async { tried.append(resuming) }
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

    func testChosenEpisodesDownloadOnceTheyGoOn() async {
        let service = FlowParseService()
        let queue = FakeDownloadQueue()
        let viewModel = HomeViewModel(parseService: service, downloadQueue: queue)
        await service.hold(urls[1])
        let episodes = urls.enumerated().map { EpisodeEntry(index: $0, url: $1, title: "t", durationSeconds: 1) }
        let batch = Task { await viewModel.submitEpisodes(episodes, autoDownload: true, targetMaxResolution: 720) }
        await wait(for: "the second request") { await service.parsed.count == 2 }
        viewModel.pauseParsing()
        await service.release(urls[1])
        let first = await batch.value
        XCTAssertEqual(first, 1)
        await viewModel.resumeParsing()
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
}
