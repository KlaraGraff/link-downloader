import CoreGraphics
import CoreKit
import Foundation
import Observation
import PanKit
import SwiftUI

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
    let orderInBatch: Int
    var state: HomeCardState
    var lastClipRange: TimeRangeSeconds?
    var enqueuedCount: Int = 0
    var enqueuedTaskIDs: Set<String> = []
    /// Files saved by this card's tasks, kept after the task list is cleared.
    var savedFiles: [String: Date] = [:]
    /// The user confirmed that an uncertain save is in Photos; it has no address to check.
    var isSaveConfirmed = false
    /// Set while a download is being added, so another tap can't add it twice.
    var isEnqueuing = false
    var isSavingCover: Bool = false

    init(
        id: String = UUID().uuidString,
        sourceURL: String,
        batchNumber: Int,
        orderInBatch: Int = 0,
        state: HomeCardState
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.batchNumber = batchNumber
        self.orderInBatch = orderInBatch
        self.state = state
    }

    /// Known without looking for the file, which may have been deleted since.
    var wasDownloaded: Bool {
        !savedFiles.isEmpty || parsedMedia?.historyHits.contains { !$0.uri.isEmpty } == true
    }

    var parsedMedia: ParsedMedia? {
        if case .video(let media, _, _) = state { return media }
        return nil
    }

    var selectedOptionIndex: Int {
        if case .video(_, let idx, _) = state { return idx }
        return 0
    }

    var pickedImages: Set<Int>? {
        if case .video(_, _, let picked) = state { return picked }
        return nil
    }

    var selectedOption: MediaOption? {
        guard let media = parsedMedia, media.options.indices.contains(selectedOptionIndex) else {
            return parsedMedia?.options.first
        }
        return media.options[selectedOptionIndex]
    }
}

struct SavedNotice: Equatable, Sendable {
    /// As long as a toast stays on screen.
    static let lifetime: TimeInterval = 2.4

    let text: String
    let count: Int
    let date: Date
}

/// What a tap on a result card's cover finds.
enum DownloadedMediaLookup: Equatable, Sendable {
    case found(ResolvedMediaAsset)
    /// Nothing to open yet; `started` when a task for it is still queued, running, paused or failed.
    case notReady(started: Bool)
    /// It was downloaded, but the file is gone.
    case missing
}

/// Classification of incoming text routed to video, pan, Telegram, or mixed flows.
enum IntakeRouteResult: Equatable, Sendable {
    case videoURLs([String])
    case panLinks([PanLink])
    case telegramLinks([TelegramLink])
    case mixed(videoURLs: [String], panLinks: [PanLink], telegramLinks: [TelegramLink])
    case none(reason: String?)
}

/// Primary call-to-action derived from `ParseErrorInfo` for error cards.
enum ErrorCardPrimaryAction: Equatable, Sendable {
    case none
    case openLogin(label: String, isProminent: Bool)
    case importCookies(label: String)
}

/// Pure, unit-testable mapping from `ParseErrorInfo` to error card buttons (WO-05).
struct ErrorCardActionPlan: Equatable, Sendable {
    let primaryAction: ErrorCardPrimaryAction
    let showsRetry: Bool
    let showsHelp: Bool
    let showsCheckCoreUpdate: Bool

    init(error: ParseErrorInfo, allowsOnlineCoreUpdate: Bool = true) {
        self.showsRetry = !error.isDead
        self.showsHelp = !error.helpTopic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.showsCheckCoreUpdate = allowsOnlineCoreUpdate && error.isOutdated

        switch error.action {
        case .importCookies:
            self.primaryAction = .importCookies(label: "导入登录信息")
        case .login:
            let label = error.site == "bilibili.com" ? "登录 B站" : "去登录"
            self.primaryAction = .openLogin(label: label, isProminent: true)
        case .loginAgain:
            let label = error.site == "bilibili.com" ? "重新登录 B站" : "重新登录"
            self.primaryAction = .openLogin(label: label, isProminent: true)
        case .maybeLogin:
            let label = error.site == "bilibili.com" ? "登录 B站" : "登录这个网站"
            self.primaryAction = .openLogin(label: label, isProminent: false)
        case .sniff, .none:
            self.primaryAction = .none
        }
    }
}

/// Pure validation helper for `ClipRangeSheet`.
enum ClipRangeValidator {
    static func validate(start: Double, end: Double, totalDuration: Double?) -> String? {
        if start < 0 {
            return "开始时间不能小于 00:00"
        }
        if end - start < 1.0 {
            return "结束时间要比开始时间晚至少 1 秒"
        }
        if let total = totalDuration, total > 0, end > total + 1.0 {
            return "结束时间超过了视频总长 \(HomeFormatting.duration(total))"
        }
        return nil
    }
}

/// Shared pure formatting & option selection helpers (zero main-thread heavy work).
enum HomeFormatting {
    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func clock(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func bytes(_ count: Int64?) -> String {
        guard let count, count > 0 else { return "" }
        let value = Double(count)
        if count < 1024 {
            return "\(count) B"
        } else if count < 1024 * 1024 {
            return String(format: "%.0f KB", value / 1024.0)
        } else if count < 1024 * 1024 * 1024 {
            return String(format: "%.1f MB", value / 1_048_576.0)
        } else {
            return String(format: "%.2f GB", value / 1_073_741_824.0)
        }
    }

    static func speed(_ bytesPerSecond: Int64) -> String {
        guard bytesPerSecond > 0 else { return "" }
        return "\(bytes(bytesPerSecond))/s"
    }

    static func count(_ value: Int) -> String {
        if value >= 10_000 {
            let formatted = String(format: "%.1f万", Double(value) / 10_000.0)
            return formatted.replacingOccurrences(of: ".0万", with: "万")
        }
        return "\(value)"
    }

    static func supportsComments(platform: String, url: String) -> Bool {
        let lowerURL = url.lowercased()
        let isBili = platform.hasPrefix("B站")
            || lowerURL.contains("bilibili.com/")
            || lowerURL.contains("b23.tv/")
            || lowerURL.contains("bili2233.cn/")
        let isYouTube = platform.lowercased().contains("youtube")
            || lowerURL.contains("youtube.com/")
            || lowerURL.contains("youtu.be/")
        return isBili || isYouTube
    }

    static func isYouTube(platform: String, url: String) -> Bool {
        let lowerURL = url.lowercased()
        return platform.lowercased().contains("youtube")
            || lowerURL.contains("youtube.com/")
            || lowerURL.contains("youtu.be/")
    }

    /// Selects the closest video option matching `maxResolution` (`0` = highest available video option).
    static func bestOptionIndex(in options: [MediaOption], maxResolution: Int) -> Int {
        guard !options.isEmpty else { return 0 }
        let videoOptions = options.enumerated().filter { $0.element.kind == .video }
        let candidates = videoOptions.isEmpty ? Array(options.enumerated()) : videoOptions

        if maxResolution <= 0 {
            return candidates.max(by: { $0.element.resolution < $1.element.resolution })?.offset ?? 0
        }

        let withinCap = candidates.filter { $0.element.resolution > 0 && $0.element.resolution <= maxResolution }
        if let bestUnderCap = withinCap.max(by: { $0.element.resolution < $1.element.resolution }) {
            return bestUnderCap.offset
        }
        return candidates.min(by: { $0.element.resolution < $1.element.resolution })?.offset ?? 0
    }

    static func optionDisplayLabel(option: MediaOption, media: ParsedMedia, pickedImages: Set<Int>?) -> String {
        let base = option.shortLabel
        if option.kind == .gallery, let picked = pickedImages, !media.galleryImages.isEmpty {
            return "\(base)（已选 \(picked.count)/\(media.galleryImages.count) 张）"
        }
        return base
    }

    static func flagsSummary(_ flags: DownloadFlags) -> String {
        var parts: [String] = []
        if flags.subtitles { parts.append("字幕") }
        if flags.cover { parts.append("封面") }
        if flags.danmaku { parts.append("弹幕版") }
        if flags.uploadToCloud { parts.append("云盘") }
        return parts.isEmpty ? "仅视频" : parts.joined(separator: " · ")
    }
}

/// Thread-safe set of currently live card IDs so `onNote` callbacks never block on MainActor.
private final class ActiveCardRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []

    func insert(_ id: String) {
        lock.lock()
        ids.insert(id)
        lock.unlock()
    }

    func remove(_ id: String) {
        lock.lock()
        ids.remove(id)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        ids.removeAll()
        lock.unlock()
    }

    func contains(_ id: String) -> Bool {
        lock.lock()
        let result = ids.contains(id)
        lock.unlock()
        return result
    }
}

/// ViewModel contract for `HomeView` (owned and completed by WO-05).
@Observable
@MainActor
final class HomeViewModel {
    private var parseService: any ParseService
    private var downloadQueue: any DownloadQueue
    private var panEngine: any PanEngine
    /// Not used to record a parse: Python does that, under the video's own key.
    private var library: (any Library)?
    private var preferencesStore: (any PreferencesStore)?
    private var mediaSaver: (any MediaSaver)?
    private var storagePaths: StoragePaths

    private var didBindEnvironment = false
    private let activeCardRegistry = ActiveCardRegistry()

    var inputText: String = ""
    var cards: [HomeResultCard] = []
    var isProcessingInput: Bool = false
    var downloadDefaults: DownloadFlags = DownloadFlags(subtitles: true)

    var activeQualityCardID: String?
    /// The list that is open.
    private(set) var episodeList: EpisodeList?
    var activeEpisodeSheet: PlaylistSheet? { episodeList?.sheet }
    /// Lists of cards on this page. Opened again, they show what was read before.
    private var keptLists: [String: EpisodeList] = [:]
    private var isOpeningList = false
    var activeGalleryCardID: String?
    var activeClipCardID: String?
    var activeCommentsCardID: String?
    var statusBannerMessage: String?

    var showFreshEmptyState: Bool = false
    var revealedCardID: String?

    // Comments export state
    var commentOptions: CommentFetchOptions = CommentFetchOptions()
    var commentProgress: CommentProgress?
    var commentResult: CommentFetchResult?
    var commentError: String?
    var isFetchingComments: Bool = false
    var isStoppingComments: Bool = false
    private var activeCommentJobID: String?

    private var batchCounter: Int = 0
    private var activeParseBatches: Int = 0
    private var isEnqueuingAll = false
    private(set) var savedNotice: SavedNotice?

    /// Maximum number of concurrent video parse tasks per batch (PLAN.md §6).
    nonisolated static let maxConcurrentVideoParses = 3

    init(
        parseService: any ParseService = FakeParseService(),
        downloadQueue: any DownloadQueue = FakeDownloadQueue(),
        panEngine: any PanEngine = FakePanEngine(),
        library: (any Library)? = nil,
        preferencesStore: (any PreferencesStore)? = nil,
        mediaSaver: (any MediaSaver)? = nil,
        storagePaths: StoragePaths = .live()
    ) {
        self.parseService = parseService
        self.downloadQueue = downloadQueue
        self.panEngine = panEngine
        self.library = library
        self.preferencesStore = preferencesStore
        self.mediaSaver = mediaSaver
        self.storagePaths = storagePaths
    }

    /// Lazily wires protocol-typed services from `AppEnvironment` once on first view appearance.
    func bindIfNeeded(core: CoreServices, panEngine: any PanEngine) {
        guard !didBindEnvironment else { return }
        didBindEnvironment = true
        self.parseService = core.parseService
        self.downloadQueue = core.downloadQueue
        self.panEngine = panEngine
        self.library = core.library
        self.preferencesStore = core.preferencesStore
        self.mediaSaver = core.mediaSaver
        self.storagePaths = core.paths
        Task { [weak self, queue = core.downloadQueue] in
            for await event in await queue.events() {
                self?.rememberSavedFile(event)
                self?.announceSaved(event)
            }
        }
    }

    func loadDefaultPreferences() async {
        guard let preferencesStore else { return }
        let prefs = await preferencesStore.load()
        downloadDefaults = prefs.defaultDownloadFlags
    }

    // MARK: - Derived Card Summaries & Lookups

    var activeQualityCard: HomeResultCard? {
        activeQualityCardID.flatMap { id in cards.first { $0.id == id } }
    }

    var activeGalleryCard: HomeResultCard? {
        activeGalleryCardID.flatMap { id in cards.first { $0.id == id } }
    }

    var activeClipCard: HomeResultCard? {
        activeClipCardID.flatMap { id in cards.first { $0.id == id } }
    }

    var activeCommentsCard: HomeResultCard? {
        activeCommentsCardID.flatMap { id in cards.first { $0.id == id } }
    }

    var readyVideoCount: Int {
        cards.reduce(0) { count, card in
            if case .video = card.state { return count + 1 }
            return count
        }
    }

    var playlistCount: Int {
        cards.reduce(0) { count, card in
            if case .playlist = card.state { return count + 1 }
            return count
        }
    }

    var parsingCount: Int {
        cards.reduce(0) { count, card in
            if case .parsing = card.state { return count + 1 }
            return count
        }
    }

    var failedRetryableCount: Int {
        cards.reduce(0) { count, card in
            if case .error(let info) = card.state, !info.isDead { return count + 1 }
            return count
        }
    }

    // MARK: - Link Classification & Parsing

    private nonisolated static let panOrTorrentURLPattern =
        #"^(?:https?://(?:(?:pan|yun)\.baidu\.com/(?:s/|p/s/|share/|wap/)|pan\.quark\.cn/s/|(?:www\.)?(?:123pan\.com|123pan\.cn|123684\.com|123865\.com|123912\.com|123592\.com)/s/|\d+\.share\.123pan\.cn/|mega\.(?:nz|co\.nz|io)/|(?:www\.)?mypikpak\.(?:com|net)/s/)|magnet:\?|https?://[^?#\s]+\.torrent(?:[?#]|$))"#

    private nonisolated static let telegramURLPattern =
        #"^(?:https?://)?(?:www\.)?(?:t|telegram)\.(?:me|dog)/(?!(?:addstickers|addemoji|addtheme|addlist|share|proxy|socks|login|iv|setlanguage|bg|confirmphone|invoice|m|boost|giftcode|contact|nft|auth|web|k|a|z|dl|apps|blog|faq|privacy|tos|api|addstickerset|stickers|emoji)(?:[/?#]|$))[A-Za-z0-9_+]"#

    nonisolated static func isPanOrTorrentURL(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.range(of: panOrTorrentURLPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    nonisolated static func isTelegramURL(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower == "tg://saved" || lower.hasPrefix("tg://") {
            return true
        }
        return trimmed.range(of: telegramURLPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Serializes detected `PanLink`s into a newline-delimited payload preserving extraction codes (`pwd`)
    /// and Mega decryption keys so `PanView` / `PanEngine.detectAll` restores every field intact.
    nonisolated static func formatPanLinksPayload(_ links: [PanLink]) -> String {
        links.map { formatPanLinkLine($0) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    nonisolated static func formatTelegramLinksPayload(_ links: [TelegramLink]) -> String {
        links.map(\.url)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private nonisolated static func formatPanLinkLine(_ link: PanLink) -> String {
        let baseURL = link.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseURL.isEmpty else { return "" }

        var formatted = baseURL
        let pwd = link.pwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pwd.isEmpty {
            let lower = baseURL.lowercased()
            if (lower.hasPrefix("http://") || lower.hasPrefix("https://")),
               var components = URLComponents(string: baseURL) {
                var queryItems = components.queryItems ?? []
                let hasPwd = queryItems.contains { item in
                    let name = item.name.lowercased()
                    return (name == "pwd" || name == "password" || name == "passcode")
                        && !(item.value ?? "").isEmpty
                }
                if !hasPwd {
                    queryItems.append(URLQueryItem(name: "pwd", value: pwd))
                    components.queryItems = queryItems
                    if let updated = components.url?.absoluteString {
                        formatted = updated
                    } else {
                        formatted = "\(baseURL) 提取码: \(pwd)"
                    }
                }
            } else {
                formatted = "\(baseURL) 提取码: \(pwd)"
            }
        }

        if link.provider == .mega,
           let key = link.extra?["key"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !key.isEmpty,
           !formatted.contains("#") {
            formatted += " 密钥: \(key)"
        }

        return formatted
    }

    func classifyInput(_ rawText: String) async -> IntakeRouteResult {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none(reason: nil) }

        let unwrapped = await parseService.unwrapLinks(in: trimmed)

        async let tgTask = panEngine.tgDetect(text: unwrapped)
        async let panTask = panEngine.detectAll(text: unwrapped)
        async let urlTask = parseService.extractURLs(from: unwrapped)

        let tgLinks = await tgTask
        let panLinks = await panTask.filter { $0.provider != .telegram }
        let extractedURLs = await urlTask

        let claimedPanURLs = Set(panLinks.map { $0.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let claimedTGURLs = Set(tgLinks.map { $0.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let videoURLs = extractedURLs.filter { url in
            let normalized = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if claimedPanURLs.contains(normalized) || claimedTGURLs.contains(normalized) {
                return false
            }
            return !Self.isPanOrTorrentURL(url) && !Self.isTelegramURL(url)
        }

        let categoryCount = (!videoURLs.isEmpty ? 1 : 0) + (!panLinks.isEmpty ? 1 : 0) + (!tgLinks.isEmpty ? 1 : 0)
        if categoryCount > 1 {
            return .mixed(videoURLs: videoURLs, panLinks: panLinks, telegramLinks: tgLinks)
        }
        if !tgLinks.isEmpty { return .telegramLinks(tgLinks) }
        if !panLinks.isEmpty { return .panLinks(panLinks) }
        if !videoURLs.isEmpty { return .videoURLs(videoURLs) }

        let reason = await parseService.noLinkReason(for: trimmed)
        return .none(reason: reason)
    }

    func submitVideoURLs(_ urls: [String], probeCollection: Bool = true) async {
        let cleaned = urls
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }

        showFreshEmptyState = false
        activeParseBatches += 1
        isProcessingInput = true
        defer {
            activeParseBatches = max(0, activeParseBatches - 1)
            isProcessingInput = activeParseBatches > 0
        }

        batchCounter += 1
        let batch = batchCounter

        // Insert placeholder cards immediately at the top while preserving intra-batch submission order.
        var newCards: [HomeResultCard] = []
        newCards.reserveCapacity(cleaned.count)
        for (offset, url) in cleaned.enumerated() {
            let card = HomeResultCard(
                sourceURL: url,
                batchNumber: batch,
                orderInBatch: offset,
                state: .parsing(waitingInQueue: false, note: "")
            )
            activeCardRegistry.insert(card.id)
            newCards.append(card)
        }
        cards.insert(contentsOf: newCards, at: 0)
        revealedCardID = newCards.first?.id

        // Dispatch parsing concurrently (capped at `maxConcurrentVideoParses`) so the backend parse pool works in parallel.
        await parseCardsConcurrently(newCards, probeCollection: probeCollection)
    }

    func retryCard(id: String) async {
        guard let card = cards.first(where: { $0.id == id }) else { return }
        activeCardRegistry.insert(card.id)
        let needsQueue = await parseService.needsQueue(url: card.sourceURL)
        card.state = .parsing(waitingInQueue: needsQueue, note: needsQueue ? "排队中…" : "")
        await parseCard(card, probeCollection: true)
    }

    func retryAllFailed() async {
        let retryCards = cards.filter { card in
            if case .error(let info) = card.state, !info.isDead {
                return true
            }
            return false
        }
        guard !retryCards.isEmpty else { return }
        for card in retryCards {
            activeCardRegistry.insert(card.id)
            card.state = .parsing(waitingInQueue: false, note: "")
        }
        await parseCardsConcurrently(retryCards, probeCollection: true)
    }

    private func parseCardsConcurrently(_ targetCards: [HomeResultCard], probeCollection: Bool) async {
        let limit = max(1, Self.maxConcurrentVideoParses)
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            let initialCount = min(limit, targetCards.count)
            while nextIndex < initialCount {
                let card = targetCards[nextIndex]
                nextIndex += 1
                group.addTask { [weak self] in
                    await self?.parseCardIfActive(card, probeCollection: probeCollection)
                }
            }
            while await group.next() != nil {
                guard nextIndex < targetCards.count else { continue }
                let card = targetCards[nextIndex]
                nextIndex += 1
                group.addTask { [weak self] in
                    await self?.parseCardIfActive(card, probeCollection: probeCollection)
                }
            }
        }
    }

    private func parseCardIfActive(_ card: HomeResultCard, probeCollection: Bool) async {
        guard activeCardRegistry.contains(card.id) else { return }
        let needsQueue = await parseService.needsQueue(url: card.sourceURL)
        guard activeCardRegistry.contains(card.id) else { return }
        if needsQueue, case .parsing = card.state {
            card.state = .parsing(waitingInQueue: true, note: "排队中（需逐个解析）")
        }
        await parseCard(card, probeCollection: probeCollection)
    }

    /// Copies a local `.torrent` file into the app cache directory off the main thread and hands its path to `panEngine`.
    func importTorrent(from sourceURL: URL) async throws -> (cachedURL: URL, panLinks: [PanLink]) {
        let cachedURL = try await TorrentImporter.importTorrent(
            from: sourceURL,
            cachesDirectory: storagePaths.caches
        )
        let detected = await panEngine.detectAll(text: cachedURL.path).filter { $0.provider != .telegram }
        return (cachedURL, detected)
    }

    func removeCard(id: String, animation: Animation? = nil) async {
        activeCardRegistry.remove(id)
        let applyRemoval = {
            self.cards.removeAll { $0.id == id }
            if self.activeQualityCardID == id { self.activeQualityCardID = nil }
            if self.activeGalleryCardID == id { self.activeGalleryCardID = nil }
            if self.activeClipCardID == id { self.activeClipCardID = nil }
            if self.activeCommentsCardID == id { self.activeCommentsCardID = nil }
        }
        if let animation {
            withAnimation(animation, applyRemoval)
        } else {
            applyRemoval()
        }
        forgetListsWithoutCard()
        await parseService.cancel(cardID: id)
    }

    func clearAllCards() async {
        let ids = cards.map(\.id)
        activeCardRegistry.removeAll()
        cards.removeAll()
        keptLists = [:]
        activeQualityCardID = nil
        activeGalleryCardID = nil
        activeClipCardID = nil
        activeCommentsCardID = nil
        for id in ids {
            await parseService.cancel(cardID: id)
        }
    }

    // MARK: - Option / Gallery / Clip / Enqueue

    func selectOption(cardID: String, optionIndex: Int) {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, _, let picked) = card.state else { return }
        let safeIndex = media.options.indices.contains(optionIndex) ? optionIndex : 0
        card.state = .video(media, selectedOptionIndex: safeIndex, pickedImages: picked)
    }

    func updatePickedImages(cardID: String, picked: Set<Int>?) {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, let optionIndex, _) = card.state else { return }
        card.state = .video(media, selectedOptionIndex: optionIndex, pickedImages: picked)
    }

    func updateClipRange(cardID: String, range: TimeRangeSeconds?) {
        guard let card = cards.first(where: { $0.id == cardID }) else { return }
        card.lastClipRange = range
    }

    func enqueueCard(
        cardID: String,
        optionIndex: Int? = nil,
        flags: DownloadFlags? = nil,
        clipRange: TimeRangeSeconds? = nil
    ) async throws -> DownloadTaskRecord? {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, let selectedIndex, let picked) = card.state else { return nil }
        guard !card.isEnqueuing else { return nil }
        card.isEnqueuing = true
        defer { card.isEnqueuing = false }
        let idx = optionIndex ?? selectedIndex
        let resolvedFlags = flags ?? downloadDefaults
        if let clipRange { card.lastClipRange = clipRange }
        let record = try await downloadQueue.enqueue(
            media: media,
            optionIndex: idx,
            flags: resolvedFlags,
            clipRange: clipRange,
            pickedImageIndices: picked?.sorted()
        )
        card.enqueuedCount += 1
        card.enqueuedTaskIDs.insert(record.id)
        return record
    }

    struct EnqueueAllResult: Equatable {
        var enqueued = 0
        var skipped = 0
        var failed = 0
    }

    /// Adds every ready card that has no download of its own yet. Nil when an earlier tap is still being handled.
    func enqueueAllReady() async -> EnqueueAllResult? {
        guard !isEnqueuingAll else { return nil }
        isEnqueuingAll = true
        defer { isEnqueuingAll = false }
        var result = EnqueueAllResult()
        for card in cards where card.parsedMedia != nil {
            if await hasOwnDownload(card) {
                result.skipped += 1
                continue
            }
            do {
                if try await enqueueCard(cardID: card.id) != nil {
                    result.enqueued += 1
                } else {
                    result.skipped += 1 // just added by its own button, or removed
                }
            } catch {
                result.failed += 1
            }
        }
        return result
    }

    /// False again once the card's downloads failed, were cancelled, or their files are gone.
    private func hasOwnDownload(_ card: HomeResultCard) async -> Bool {
        let known = card.enqueuedTaskIDs
        let tasks = await downloadQueue.tasks().filter { known.contains($0.id) }
        // Added by its own button while the list was read.
        if card.isEnqueuing || card.enqueuedTaskIDs != known || card.isSaveConfirmed { return true }
        // A save that Photos could not confirm waits for the user's answer; another copy could be a duplicate.
        if tasks.contains(where: { $0.status.isActive || $0.status == .paused || $0.needsPhotoConfirmation }) {
            return true
        }
        for uri in Set(card.savedFiles.keys).union(tasks.compactMap(\.savedURI)) {
            if let asset = await mediaSaver?.resolveAsset(savedURI: uri), asset != .missing { return true }
        }
        return card.isEnqueuing || card.enqueuedTaskIDs != known
    }

    // MARK: - Episodes / Collections / Bilibili Favorites

    func openEpisodeSheet(forKey key: String) async throws {
        func isShown() -> Bool { cards.contains { $0.parsedMedia?.key == key } }
        let wasShown = isShown()
        try await openList(unless: { wasShown && !isShown() }) { try await parseService.collectionEntries(key: key) }
    }

    func openPlaylistSheet(_ sheet: PlaylistSheet) {
        let list = keptLists[sheet.key] ?? EpisodeList(sheet: sheet, service: parseService)
        keptLists[sheet.key] = list
        forgetListsWithoutCard()
        show(list)
    }

    private func forgetListsWithoutCard() {
        let keys = Set(cards.compactMap { if case .playlist(let sheet) = $0.state { sheet.key } else { nil } })
        keptLists = keptLists.filter { keys.contains($0.key) }
    }

    func openBiliFavorites() async throws {
        try await openList { try await parseService.biliFavorites() }
    }

    func openDouyinFavorites() async throws {
        try await openList { try await parseService.douyinFavorites() }
    }

    func importKuaishouCatalog(from file: URL) async throws {
        try await openList {
            guard let text = await KuaishouCatalogFile.text(of: file) else {
                throw EpisodeListError(message: "无法读取快手选集清单，请选择有效的文本文件")
            }
            return try await parseService.importKuaishouCatalog(text: text)
        }
    }

    /// One at a time. A list that the user opened in the meantime stays.
    private func openList(unless isUnwanted: () -> Bool = { false }, _ read: () async throws -> PlaylistSheet) async throws {
        guard !isOpeningList, episodeList == nil else { return }
        isOpeningList = true
        defer { isOpeningList = false }
        let sheet = try await read()
        if episodeList == nil, !isUnwanted() { show(EpisodeList(sheet: sheet, service: parseService)) }
    }

    private func show(_ list: EpisodeList) {
        closeEpisodeList()
        list.showSeriesProgress()
        episodeList = list
    }

    func closeEpisodeList() {
        episodeList?.close()
        episodeList = nil
    }

    /// Adds selected episodes from `EpisodePickerSheet` to Home cards and optionally auto-enqueues them.
    func submitEpisodes(
        _ episodes: [EpisodeEntry],
        autoDownload: Bool,
        targetMaxResolution: Int
    ) async -> Int {
        await submitLinks(episodes.map(\.url), autoDownload: autoDownload, targetMaxResolution: targetMaxResolution)
    }

    /// Adds cards for links picked from a list. Returns how many downloads started.
    func submitLinks(_ links: [String], autoDownload: Bool, targetMaxResolution: Int) async -> Int {
        let urls = links.filter { !$0.isEmpty }
        guard !urls.isEmpty else { return 0 }

        let beforeIDs = Set(cards.map(\.id))
        await submitVideoURLs(urls, probeCollection: false)

        guard autoDownload else { return 0 }
        var enqueuedCount = 0
        let addedCards = cards.filter { !beforeIDs.contains($0.id) }
        for card in addedCards {
            guard case .video(let media, _, _) = card.state else { continue }
            let chosenIndex = HomeFormatting.bestOptionIndex(in: media.options, maxResolution: targetMaxResolution)
            selectOption(cardID: card.id, optionIndex: chosenIndex)
            if (try? await enqueueCard(cardID: card.id, optionIndex: chosenIndex)) != nil {
                enqueuedCount += 1
            }
        }
        return enqueuedCount
    }

    // MARK: - Open Downloaded File

    /// Finds the newest file still present for this card. `videoKey` alone identifies a video: several
    /// on one page can share both link and title, so History rows are not matched by those.
    func downloadedMedia(cardID: String) async -> DownloadedMediaLookup {
        guard let card = cards.first(where: { $0.id == cardID }), let media = card.parsedMedia else {
            return .notReady(started: false)
        }
        let videoKey = media.videoKey ?? ""
        let tasks = await downloadQueue.tasks().filter {
            card.enqueuedTaskIDs.contains($0.id) || (!videoKey.isEmpty && $0.mediaKey == videoKey)
        }

        var saved: [(uri: String, date: Date)] = card.savedFiles.map { ($0.key, $0.value) }
        saved += tasks.compactMap { task in task.savedURI.map { ($0, task.updatedAt) } }
        saved += media.historyHits.map { ($0.uri, Date(timeIntervalSince1970: $0.timestamp)) }

        for entry in saved.sorted(by: { $0.date > $1.date }) where !entry.uri.isEmpty {
            let asset = await mediaSaver?.resolveAsset(savedURI: entry.uri) ?? .missing
            if asset != .missing { return .found(asset) }
        }
        if tasks.contains(where: { $0.status.isActive || $0.status == .paused || $0.status == .failed }) {
            return .notReady(started: true)
        }
        let wasDownloaded = !saved.isEmpty || card.isSaveConfirmed || tasks.contains { $0.status == .done }
        return wasDownloaded ? .missing : .notReady(started: false)
    }

    /// Finishes that follow each other within the time a toast stays become one count, not a row of toasts.
    func announceSaved(_ event: DownloadQueueEvent, now: Date = Date()) {
        guard case .taskCompleted(_, let message) = event, !message.isEmpty else { return }
        let isFollowUp = savedNotice.map { now.timeIntervalSince($0.date) < SavedNotice.lifetime } ?? false
        let count = isFollowUp ? (savedNotice?.count ?? 0) + 1 : 1
        savedNotice = SavedNotice(text: count == 1 ? message : "✓ \(count) 个下载都已保存", count: count, date: now)
    }

    /// A finished task may be cleared from the list before its card is used again.
    func rememberSavedFile(_ event: DownloadQueueEvent) {
        let record: DownloadTaskRecord
        switch event {
        case .taskCompleted(let done, _), .taskUpdated(let done): record = done
        default: return
        }
        guard record.status == .done else { return }
        for card in cards where card.enqueuedTaskIDs.contains(record.id) {
            if let uri = record.savedURI {
                card.savedFiles[uri] = record.updatedAt
            } else {
                card.isSaveConfirmed = true
            }
        }
    }

    // MARK: - Cover Save

    func saveCover(cardID: String) async throws -> URL {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, _, _) = card.state else {
            throw PythonBridgeError.remoteError(code: "no_card", message: "找不到对应的视频卡片")
        }
        card.isSavingCover = true
        defer { card.isSavingCover = false }

        let coversDir = storagePaths.documentsCategoryDir(.covers)
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        }.value
        let downloadedURL = try await parseService.downloadCover(mediaKey: media.key, outputDirectory: coversDir)
        if let mediaSaver {
            let safeName = mediaSaver.safeFilename(media.title, maxLength: 60)
            let ext = downloadedURL.pathExtension.isEmpty ? "jpg" : downloadedURL.pathExtension
            return try await mediaSaver.saveExtra(fileURL: downloadedURL, category: .covers, filename: "\(safeName).\(ext)")
        }
        return downloadedURL
    }

    // MARK: - Comments Export

    func openComments(cardID: String) {
        if activeCommentsCardID != cardID && !isFetchingComments {
            commentProgress = nil
            commentResult = nil
            commentError = nil
        }
        activeCommentsCardID = cardID
    }

    func startCommentsExport(for cardID: String, options: CommentFetchOptions? = nil) async {
        guard !isFetchingComments,
              let card = cards.first(where: { $0.id == cardID }),
              case .video(let media, _, _) = card.state else { return }

        let resolvedOptions = options ?? commentOptions
        commentOptions = resolvedOptions
        isFetchingComments = true
        isStoppingComments = false
        commentError = nil
        commentResult = nil
        commentProgress = CommentProgress(stage: "正在准备抓取评论…")

        let jobID = UUID().uuidString
        activeCommentJobID = jobID

        let outputRoot = storagePaths.documentsCategoryDir(.comments)
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)
        }.value

        do {
            let result = try await parseService.fetchComments(
                url: media.sourceURL,
                options: resolvedOptions,
                outputRoot: outputRoot,
                jobID: jobID,
                onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.commentProgress = progress
                    }
                }
            )
            commentResult = result
        } catch {
            commentError = error.localizedDescription
        }

        isFetchingComments = false
        isStoppingComments = false
        activeCommentJobID = nil
    }

    func stopCommentsExport() async {
        guard let jobID = activeCommentJobID, !isStoppingComments else { return }
        isStoppingComments = true
        await parseService.cancelComments(jobID: jobID)
    }

    // MARK: - Internal Parse Execution

    private func updateParsingNote(cardID: String, note: String) {
        guard let card = cards.first(where: { $0.id == cardID }),
              case .parsing = card.state else { return }
        card.state = .parsing(waitingInQueue: false, note: note)
    }

    private func parseCard(_ card: HomeResultCard, probeCollection: Bool) async {
        let cardID = card.id
        let registry = activeCardRegistry
        do {
            let outcome = try await parseService.parseOutcome(
                url: card.sourceURL,
                probeCollection: probeCollection,
                cardID: cardID,
                onNote: { [weak self] text in
                    let alive = registry.contains(cardID)
                    if alive {
                        Task { @MainActor [weak self] in
                            self?.updateParsingNote(cardID: cardID, note: text)
                        }
                    }
                    return alive
                }
            )
            guard activeCardRegistry.contains(cardID) else { return }

            switch outcome {
            case .video(let media):
                card.state = .video(media, selectedOptionIndex: 0, pickedImages: nil)
                prefetchCovers(for: [media])
            case .multipleVideos(let list):
                prefetchCovers(for: list)
                if let first = list.first {
                    card.state = .video(first, selectedOptionIndex: 0, pickedImages: nil)
                }
                if let anchorIndex = cards.firstIndex(where: { $0.id == cardID }) {
                    var extras: [HomeResultCard] = []
                    for (offset, extra) in list.dropFirst().enumerated() {
                        let extraCard = HomeResultCard(
                            sourceURL: extra.sourceURL,
                            batchNumber: card.batchNumber,
                            orderInBatch: card.orderInBatch + offset + 1,
                            state: .video(extra, selectedOptionIndex: 0, pickedImages: nil)
                        )
                        activeCardRegistry.insert(extraCard.id)
                        extras.append(extraCard)
                    }
                    cards.insert(contentsOf: extras, at: anchorIndex + 1)
                }
            case .playlist(let sheet):
                card.state = .playlist(sheet)
            case .videosAndPlaylist(let list, let sheet):
                prefetchCovers(for: list)
                if let first = list.first {
                    card.state = .video(first, selectedOptionIndex: 0, pickedImages: nil)
                } else {
                    card.state = .playlist(sheet)
                }
                openPlaylistSheet(sheet)
            }
        } catch PythonBridgeError.cancelled {
            // Card was removed or explicitly cancelled; do not overwrite with error.
        } catch let parseError as ParseErrorInfo {
            guard activeCardRegistry.contains(cardID) else { return }
            card.state = .error(parseError)
        } catch {
            guard activeCardRegistry.contains(cardID) else { return }
            card.state = .error(ParseErrorInfo(title: "解析失败", body: error.localizedDescription))
        }
    }

    private func prefetchCovers(for items: [ParsedMedia]) {
        let coverURLs = items.compactMap(\.coverURL)
        if !coverURLs.isEmpty {
            CoverImagePipeline.startPrefetching(urls: coverURLs, targetSize: CGSize(width: 112, height: 64))
        }
        let stripThumbURLs = items.flatMap { media in
            media.galleryImages.prefix(4).compactMap { item in
                URL(string: item.thumbnailURL.isEmpty ? item.originalURL : item.thumbnailURL)
            }
        }
        if !stripThumbURLs.isEmpty {
            CoverImagePipeline.startPrefetching(urls: stripThumbURLs, targetSize: CGSize(width: 36, height: 36))
        }
    }
}
