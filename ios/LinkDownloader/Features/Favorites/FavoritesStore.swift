import Foundation
import Observation

/// The favourites list and the stars of the cards on screen. One instance for the whole app.
///
/// Requests run one after another, so an older answer can't undo a star that was just set. Two cards can lead to the
/// same favourite (share parameters differ), so each answer covers every card on screen.
@Observable
@MainActor
final class FavoritesStore {
    struct Mark: Equatable {
        /// The address to keep. Empty: this card gets no star.
        let link: String
        /// The address already kept. Empty: not a favourite.
        let saved: String
    }

    static let failure = "收藏夹操作失败，请稍后重试"

    private(set) var book: FavoriteBook?
    private(set) var loadFailed = false
    private(set) var isWriting = false
    private var marks: [FavoriteCandidate.Card: Mark] = [:]

    @ObservationIgnored private var onScreen: [FavoriteCandidate.Card: Int] = [:]
    @ObservationIgnored private var isCheckScheduled = false
    @ObservationIgnored private var last: Task<Void, Never>?
    private let service: any FavoritesService

    init(service: any FavoritesService) {
        self.service = service
    }

    func mark(for candidate: FavoriteCandidate) -> Mark? {
        marks[candidate.card]
    }

    // MARK: - Cards on screen

    /// Cards that appear together are checked together.
    func watch(_ candidate: FavoriteCandidate) {
        onScreen[candidate.card, default: 0] += 1
        checkNewCards()
    }

    /// Also called when Python has started: a card can be on screen before that.
    func checkNewCards() {
        guard !isCheckScheduled, onScreen.keys.contains(where: { marks[$0] == nil }) else { return }
        isCheckScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            await inOrder {
                self.isCheckScheduled = false
                let missing = self.onScreen.keys.filter { self.marks[$0] == nil }
                if !missing.isEmpty { _ = await self.send(FavoriteRequest(op: "check"), cards: missing) }
            }
        }
    }

    func unwatch(_ candidate: FavoriteCandidate) {
        guard let count = onScreen[candidate.card] else { return }
        onScreen[candidate.card] = count > 1 ? count - 1 : nil
        if count == 1 { marks[candidate.card] = nil }
    }

    /// Adds or removes a card's link. Returns the message to show.
    func toggle(_ candidate: FavoriteCandidate) async -> String? {
        let tapped = marks[candidate.card]
        return await write {
            // An earlier request may have changed it since the tap. The card may also be gone by now.
            guard let mark = self.marks[candidate.card] ?? tapped, !mark.link.isEmpty else { return nil }
            var request = FavoriteRequest(op: "remove", url: mark.saved)
            if mark.saved.isEmpty {
                request = FavoriteRequest(
                    op: "add",
                    url: mark.link,
                    // A title that only repeats the address must not bring back what was cut from it.
                    title: candidate.title == candidate.card.url ? mark.link : candidate.title,
                    platform: candidate.platform,
                    uploader: candidate.uploader
                )
            }
            return await self.send(request) ?? (mark.saved.isEmpty ? "已加入收藏夹" : "已取消收藏")
        }
    }

    // MARK: - Favourites page

    /// Returns the error, or nil after success. The old list stays after an error.
    @discardableResult
    func refresh() async -> String? {
        await inOrder {
            let error = await self.send(FavoriteRequest(op: "list"))
            self.loadFailed = error != nil
            return error
        }
    }

    /// Returns the error to show, or nil after success. Nothing changes after an error.
    func edit(_ request: FavoriteRequest) async -> String? {
        await write { await self.send(request) }
    }

    // MARK: - Requests

    private func write(_ work: @escaping @MainActor () async -> String?) async -> String? {
        guard !isWriting else { return "正在保存上一次的改动，请稍后再试" }
        isWriting = true
        defer { isWriting = false }
        return await inOrder(work)
    }

    @discardableResult
    private func inOrder<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        let previous = last
        let task = Task {
            await previous?.value
            return await work()
        }
        last = Task { _ = await task.value }
        return await task.value
    }

    private func send(_ request: FavoriteRequest, cards: [FavoriteCandidate.Card]? = nil) async -> String? {
        var request = request
        let cards = cards ?? Array(onScreen.keys)
        request.check = cards.isEmpty ? nil : cards
        guard let reply = try? await service.run(request) else { return Self.failure }
        if let error = reply.error { return error }
        if let book = reply.book { self.book = book }
        for (card, pair) in zip(cards, reply.checked ?? []) where pair.count == 2 && onScreen[card] != nil {
            marks[card] = Mark(link: pair[0], saved: pair[1])
        }
        return nil
    }
}
