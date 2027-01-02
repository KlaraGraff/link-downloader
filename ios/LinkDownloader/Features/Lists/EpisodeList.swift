import CoreKit
import Foundation
import Observation

/// One open list: which source is shown and how far it was read. Follows `EpisodeSheet` in the Android app.
@MainActor
@Observable
final class EpisodeList {
    enum ReadMode { case page, quick, all }

    private(set) var sheet: PlaylistSheet
    private(set) var message = ""
    private(set) var isReading = false
    /// A source is being opened, or the login of a private list is being checked.
    private(set) var isBusy = false
    /// The private list had to be closed. The page shows this after it is gone.
    private(set) var closedMessage: String?

    private let service: any EpisodeListReading
    private let pause: @Sendable (Duration) async throws -> Void
    private let now: () -> ContinuousClock.Instant
    private var reader: Task<Void, Never>?
    /// What was read of the other sources of this list.
    private var pages: [String: (entries: [EpisodeEntry], cursor: EpisodeCursor)] = [:]
    /// Python has kept the page already, so it is shown even after a stop.
    private var isAccepting = false
    /// A private list cannot be opened again.
    private var isClosed = false
    /// Changes when the page is closed, so that a source that opens late is dropped.
    private var turn = 0

    init(
        sheet: PlaylistSheet,
        service: any EpisodeListReading,
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.sheet = sheet
        self.service = service
        self.pause = pause
        self.now = now
    }

    // MARK: What is shown

    var source: String { sheet.activeSource }
    var cursor: EpisodeCursor? { sheet.extra.cursor }
    var isDouyin: Bool { sheet.platform == "抖音" || sheet.kind == "抖音主页" || source.hasPrefix("douyin:") }
    var isKuaishou: Bool { sheet.platform == "快手" || sheet.kind == "快手主页" }
    var isProfile: Bool { sheet.kind == "抖音主页" || sheet.kind == "快手主页" }
    /// The user's own Douyin favourites.
    var isPrivate: Bool { isDouyin && sheet.extra.isPrivate }
    var isSeries: Bool { isKuaishou && source.hasPrefix("ksseries:") }
    var activeSource: EpisodeSource? { sheet.sources.first { $0.key == source } }
    var rowKind: String { activeSource.map(\.kind).flatMap { $0.isEmpty ? nil : $0 } ?? sheet.kind }
    /// Songs are only listed, they cannot be added.
    var isSongs: Bool { isPrivate && rowKind == "音乐" }
    var canSelectFollowing: Bool {
        sheet.currentIndex >= 0 && (sheet.extra.isLocalCatalog || !(isKuaishou && sheet.kind == "短剧"))
    }

    /// The list is read page by page.
    var isPaged: Bool {
        cursor != nil && (isKuaishou || isDouyin || source.hasPrefix("opus:") || source.hasPrefix("up:"))
    }

    /// 0: not known, or the site counts fewer works than were found.
    var progressTotal: Int {
        guard let cursor else { return 0 }
        return (1..<max(sheet.entries.count, 1)).contains(cursor.numbered) ? 0 : cursor.total
    }

    // MARK: Sources

    func switchSource(to key: String) async {
        guard !isClosed, !isBusy, !isAccepting, key != source, !sheet.key.isEmpty else { return }
        stopReading()
        message = ""
        if !isPrivate, restore(key) { return }
        isBusy = true
        let mine = turn
        defer { if mine == turn { isBusy = false } }
        do {
            if isPrivate, pages[key] != nil {
                try await service.verifyDouyinFavorites(key: sheet.key)
                if mine == turn { _ = restore(key) }
                return
            }
            let page = try await service.openSource(key: sheet.key, source: key)
            guard mine == turn else { return }
            if isProfile, page.hasSources {
                let sources = try await service.acceptSources(key: sheet.key, source: key, page: page)
                guard mine == turn else { return }
                if !sources.isEmpty { sheet.sources = sources }
            }
            select(key, entries: page.entries, cursor: page.cursor)
            sheet.extra.note = page.note
        } catch {
            guard mine == turn else { return }
            fail(error) { "读取列表失败：\($0)" }
        }
    }

    private func select(_ key: String, entries: [EpisodeEntry], cursor: EpisodeCursor?) {
        if let old = self.cursor { pages[source] = (sheet.entries, old) }
        sheet = sheet.switchingSource(to: key, entries: entries)
        sheet.extra.cursor = cursor
        sheet.extra.note = isKuaishou ? cursor?.note ?? "" : ""
        message = ""
    }

    private func restore(_ key: String) -> Bool {
        guard let page = pages.removeValue(forKey: key) else { return false }
        select(key, entries: page.entries, cursor: page.cursor)
        showSeriesProgress()
        return true
    }

    /// Opened again: says that the earlier progress is still there.
    func showSeriesProgress() {
        guard isSeries, !isReading, message.isEmpty, let cursor, cursor.next > 2, !cursor.note.contains("继续读取") else { return }
        message = Self.join(cursor.note, "上次进度已保留，可继续读取")
    }

    // MARK: Pages

    func read(_ mode: ReadMode) {
        guard !isClosed, !isReading, !isBusy, !isAccepting, isPaged, mode != .quick || isSeries else { return }
        message = ""
        isReading = true
        let source = source
        reader = Task { [weak self] in await self?.readPages(mode, source: source) }
    }

    func stop() {
        guard isReading else { return }
        stopReading()
        message = "已停止"
    }

    private func stopReading() {
        reader?.cancel()
        reader = nil
        isReading = false
    }

    /// One page at a time. A page that comes back after a stop, a switch or a close is dropped.
    private func readPages(_ mode: ReadMode, source: String) async {
        let started = now()
        do {
            while let cursor, cursor.next > 0 {
                let page = try await service.nextPage(key: sheet.key, source: source, cursor: cursor, seen: sheet.entries)
                guard !Task.isCancelled, !isClosed else { return }
                guard let next = page.cursor else { throw EpisodeListError(message: "读取失败，请重试") }
                if isProfile, page.hasSources {
                    let sources = try await service.acceptSources(key: sheet.key, source: source, page: page)
                    guard !Task.isCancelled, !isClosed else { return }
                    if !sources.isEmpty { sheet.sources = sources }
                }
                if isSeries {
                    guard try await accept(page, next: next, after: cursor.next, source: source) else { break }
                }
                guard !isClosed, self.source == source else { return }
                if isKuaishou { sheet.extra.note = next.note }
                sheet.append(page.entries)
                sheet.extra.cursor = next
                guard !Task.isCancelled else { return }
                if mode == .page || next.next == 0 || (source.hasPrefix("opus:") && page.entries.isEmpty) { break }
                if mode == .quick, next.pausesQuickSearch || now() - started >= .seconds(180) {
                    message = Self.join(next.note, "快速查找已暂停，可再次快速查找或点「读取剩余全部」")
                    break
                }
                if isKuaishou || isDouyin, next.next <= cursor.next { break }
                // Kuaishou's own reader already waits between requests. This leaves time to stop.
                try await pause(isSeries ? .milliseconds(50) : isDouyin ? .seconds(4) : .milliseconds(500))
            }
        } catch {
            guard !Task.isCancelled else { return }
            fail(error) { $0 }
        }
        guard !Task.isCancelled else { return }
        reader = nil
        isReading = false
    }

    private func accept(_ page: EpisodeListPage, next: EpisodeCursor, after previous: Int, source: String) async throws -> Bool {
        guard next.next == 0 || next.next > previous else {
            message = "快手未返回新的一页，已保留读到的作品，请稍后重试"
            return false
        }
        guard !isProfile else { return true }
        isAccepting = true
        defer { isAccepting = false }
        let accepted = try await service.acceptSeriesPage(key: sheet.key, source: source, previous: previous, page: page)
        if !accepted { message = "选集进度已变化，已保留读到的作品，请重新打开选集" }
        return accepted
    }

    /// The human check is done. The list's web page is gone, so reading starts again from the card.
    func humanCheckDone(site: String, cookiesByDomain: [String: [String: String]]) async throws {
        try await service.humanCheckDone(site: site, cookiesByDomain: cookiesByDomain, page: cursor?.verifyURL ?? "")
        sheet.extra.cursor = cursor?.verified(note: "验证做好了。前面读到的可以先勾选下载；要接着往下读，请重新解析这个链接")
        message = ""
    }

    // MARK: Login and closing

    /// Before works of a private list are added: is it still the same account?
    func confirmAccount() async -> Bool {
        guard !isClosed, !isBusy else { return false }
        guard isPrivate else { return true }
        stopReading()
        isBusy = true
        let mine = turn
        defer { if mine == turn { isBusy = false } }
        do {
            try await service.verifyDouyinFavorites(key: sheet.key)
            return mine == turn
        } catch {
            guard mine == turn else { return false }
            close(saying: (error as? EpisodeListError)?.message ?? "未能确认登录账号，请重试")
            return false
        }
    }

    /// Stops all work. Nothing of a private list is kept: without its sheet, Python closes the web page as well.
    func close() {
        turn += 1
        stopReading()
        isBusy = false
        message = ""
        guard isPrivate else { return }
        isClosed = true
        pages = [:]
        sheet = PlaylistSheet(key: "", kind: sheet.kind, title: "", platform: sheet.platform)
    }

    private func close(saying text: String) {
        close()
        closedMessage = text
    }

    private func fail(_ error: Error, text: (String) -> String) {
        guard !isClosed else { return }
        let error = error as? EpisodeListError
        if isPrivate, error?.loginChanged == true {
            close(saying: error?.message ?? "")
        } else {
            message = error.map { text($0.message) } ?? "读取失败，请重试"
        }
    }

    private static func join(_ parts: String...) -> String { parts.filter { !$0.isEmpty }.joined(separator: "。") }
}
