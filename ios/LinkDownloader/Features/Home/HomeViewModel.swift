import CoreKit
import Foundation
import Observation
import PanKit

/// Card presentation state on the Home screen (PLAN.md §7 / §15.7).
enum HomeCardState: Equatable, Sendable {
    case parsing(waitingInQueue: Bool, note: String)
    case video(ParsedMedia, selectedOptionIndex: Int, pickedImages: Set<Int>?)
    case playlist(PlaylistSheet)
    case error(ParseErrorInfo)
}

/// One parsed link card displayed in `HomeView`.
@Observable
@MainActor
final class HomeResultCard: Identifiable {
    let id: String
    let sourceURL: String
    let batchNumber: Int
    var state: HomeCardState
    var lastClipRange: TimeRangeSeconds?

    init(id: String = UUID().uuidString, sourceURL: String, batchNumber: Int, state: HomeCardState) {
        self.id = id
        self.sourceURL = sourceURL
        self.batchNumber = batchNumber
        self.state = state
    }
}

/// Classification of incoming text routed to video, pan, or Telegram flows.
enum IntakeRouteResult: Equatable, Sendable {
    case videoURLs([String])
    case panLinks([PanLink])
    case telegramLinks([TelegramLink])
    case none(reason: String?)
}

/// ViewModel contract for `HomeView` (owned and completed by WO-05).
@Observable
@MainActor
final class HomeViewModel {
    private let parseService: any ParseService
    private let downloadQueue: any DownloadQueue
    private let panEngine: any PanEngine

    var inputText: String = ""
    var cards: [HomeResultCard] = []
    var isProcessingInput: Bool = false
    var downloadDefaults: DownloadFlags = DownloadFlags(subtitles: true)

    var activeQualityCardID: String?
    var activeEpisodeSheet: PlaylistSheet?
    var activeGalleryCardID: String?
    var activeClipCardID: String?
    var activeCommentsCardID: String?
    var statusBannerMessage: String?

    private var batchCounter: Int = 0

    init(
        parseService: any ParseService = FakeParseService(),
        downloadQueue: any DownloadQueue = FakeDownloadQueue(),
        panEngine: any PanEngine = FakePanEngine()
    ) {
        self.parseService = parseService
        self.downloadQueue = downloadQueue
        self.panEngine = panEngine
    }

    func classifyInput(_ rawText: String) async -> IntakeRouteResult {
        let unwrapped = await parseService.unwrapLinks(in: rawText)
        let tgLinks = await panEngine.tgDetect(text: unwrapped)
        if !tgLinks.isEmpty { return .telegramLinks(tgLinks) }

        let panLinks = await panEngine.detectAll(text: unwrapped)
        if !panLinks.isEmpty { return .panLinks(panLinks) }

        let urls = await parseService.extractURLs(from: unwrapped)
        if !urls.isEmpty { return .videoURLs(urls) }

        let reason = await parseService.noLinkReason(for: rawText)
        return .none(reason: reason)
    }

    func submitVideoURLs(_ urls: [String], probeCollection: Bool = true) async {
        guard !urls.isEmpty else { return }
        isProcessingInput = true
        defer { isProcessingInput = false }

        batchCounter += 1
        let batch = batchCounter

        for url in urls {
            let card = HomeResultCard(
                sourceURL: url,
                batchNumber: batch,
                state: .parsing(waitingInQueue: false, note: "")
            )
            cards.insert(card, at: 0)
            await parseCard(card, probeCollection: probeCollection)
        }
    }

    func retryCard(id: String) async {
        guard let card = cards.first(where: { $0.id == id }) else { return }
        card.state = .parsing(waitingInQueue: false, note: "")
        await parseCard(card, probeCollection: true)
    }

    func removeCard(id: String) async {
        await parseService.cancel(cardID: id)
        cards.removeAll { $0.id == id }
    }

    func selectOption(cardID: String, optionIndex: Int) {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, _, let picked) = card.state else { return }
        card.state = .video(media, selectedOptionIndex: optionIndex, pickedImages: picked)
    }

    func updatePickedImages(cardID: String, picked: Set<Int>?) {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, let optionIndex, _) = card.state else { return }
        card.state = .video(media, selectedOptionIndex: optionIndex, pickedImages: picked)
    }

    func enqueueCard(
        cardID: String,
        optionIndex: Int? = nil,
        flags: DownloadFlags? = nil,
        clipRange: TimeRangeSeconds? = nil
    ) async throws -> DownloadTaskRecord? {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, let selectedIndex, let picked) = card.state else { return nil }
        let idx = optionIndex ?? selectedIndex
        let resolvedFlags = flags ?? downloadDefaults
        if let clipRange { card.lastClipRange = clipRange }
        return try await downloadQueue.enqueue(
            media: media,
            optionIndex: idx,
            flags: resolvedFlags,
            clipRange: clipRange,
            pickedImageIndices: picked?.sorted()
        )
    }

    func openEpisodeSheet(forKey key: String) async throws {
        activeEpisodeSheet = try await parseService.collectionEntries(key: key)
    }

    func switchEpisodeSource(key: String, source: String) async throws {
        let entries = try await parseService.collectionSwitch(key: key, source: source)
        guard let current = activeEpisodeSheet else { return }
        activeEpisodeSheet = PlaylistSheet(
            key: current.key,
            kind: current.kind,
            title: current.title,
            platform: current.platform,
            uploader: current.uploader,
            label: current.label,
            summary: current.summary,
            currentIndex: current.currentIndex,
            entries: entries,
            episodeCount: current.episodeCount,
            activeSource: source,
            sources: current.sources
        )
    }

    private func parseCard(_ card: HomeResultCard, probeCollection: Bool) async {
        do {
            let outcome = try await parseService.parseOutcome(
                url: card.sourceURL,
                probeCollection: probeCollection,
                cardID: card.id,
                onNote: { _ in true }
            )
            switch outcome {
            case .video(let media):
                card.state = .video(media, selectedOptionIndex: 0, pickedImages: nil)
            case .multipleVideos(let list):
                if let first = list.first {
                    card.state = .video(first, selectedOptionIndex: 0, pickedImages: nil)
                }
                for extra in list.dropFirst() {
                    let extraCard = HomeResultCard(
                        sourceURL: extra.sourceURL,
                        batchNumber: card.batchNumber,
                        state: .video(extra, selectedOptionIndex: 0, pickedImages: nil)
                    )
                    cards.insert(extraCard, at: 0)
                }
            case .playlist(let sheet):
                card.state = .playlist(sheet)
            case .videosAndPlaylist(let list, let sheet):
                if let first = list.first {
                    card.state = .video(first, selectedOptionIndex: 0, pickedImages: nil)
                } else {
                    card.state = .playlist(sheet)
                }
                activeEpisodeSheet = sheet
            }
        } catch let parseError as ParseErrorInfo {
            card.state = .error(parseError)
        } catch {
            card.state = .error(ParseErrorInfo(title: "解析失败", body: error.localizedDescription))
        }
    }
}
