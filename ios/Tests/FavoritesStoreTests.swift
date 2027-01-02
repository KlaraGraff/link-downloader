import CoreKit
import Foundation
import XCTest
@testable import LinkDownloader

private let link = "https://example.org/watch/1"
private let other = "https://example.org/watch/2"

private actor MockFavorites: FavoritesService {
    private(set) var requests: [FavoriteRequest] = []
    private var saved = ""
    private var error: String?

    init(saved: String = "") { self.saved = saved }

    func fail(_ message: String?) { error = message }

    func run(_ request: FavoriteRequest) async throws -> FavoriteReply {
        requests.append(request)
        // Lets a request that was sent out of order overtake this one.
        try await Task.sleep(for: .milliseconds(requests.count == 1 ? 30 : 1))
        if let error { return try reply(["error": error]) }
        if request.op == "add" { saved = request.url ?? "" }
        if request.op == "remove" { saved = "" }
        var answer: [String: Any] = [:]
        if let check = request.check {
            answer["checked"] = check.map { [$0.url.hasPrefix("http") ? String($0.url.prefix { $0 != "#" }) : "", $0.url.hasPrefix(link) ? saved : ""] }
        }
        if request.op != "check" { answer.merge(try book()) { $1 } }
        return try reply(answer)
    }

    private func reply(_ object: [String: Any]) throws -> FavoriteReply {
        try JSONDecoder().decode(FavoriteReply.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func book() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(Self.bookJSON.utf8)) as? [String: Any] ?? [:]
    }

    static let bookJSON = """
    {"folders":[{"id":5,"name":"画图"}],"bytes":4294967296,"items":[
    {"url":"\(link)","title":"猫","platform":"B站","uploader":"Alice","folder":5,"at":2.0,"cached":true},
    {"url":"\(other)","title":"画集","platform":"Pixiv","uploader":"","folder":0,"at":1.0,"cached":false}]}
    """
}

private struct RawRuntime: PythonRuntime {
    let answer: String
    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func call(function: String, argsJSON: String) async throws -> String { answer }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "", ytdlpVersion: "", extractorCount: 0, preloadDurationMs: 0, isReady: true)
    }
}

@MainActor
final class FavoritesStoreTests: XCTestCase {
    private func card(_ url: String, title: String = "名字") -> FavoriteCandidate {
        FavoriteCandidate(url: url, title: title, platform: "B站", uploader: "Alice")
    }

    private func waitForMark(_ store: FavoritesStore, _ card: FavoriteCandidate) async throws {
        for _ in 0..<200 where store.mark(for: card) == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(store.mark(for: card))
    }

    func testCardsAreCheckedTogetherAndAStarRemovesTheLinkThatWasKept() async throws {
        let service = MockFavorites(saved: link)
        let store = FavoritesStore(service: service)
        let alias = card(link + "?utm_source=1")
        store.watch(card(link)); store.watch(alias); store.watch(alias); store.watch(card("file:///x"))
        store.unwatch(alias)
        try await waitForMark(store, alias)
        let first = await service.requests
        XCTAssertEqual(first.map(\.op), ["check"])
        XCTAssertEqual(first[0].check?.count, 3)
        XCTAssertEqual(store.mark(for: alias)?.saved, link)
        XCTAssertEqual(store.mark(for: card("file:///x"))?.link, "")

        let removed = await store.toggle(alias)
        XCTAssertEqual(removed, "已取消收藏")
        XCTAssertEqual(store.mark(for: card(link))?.saved, "")
        let added = await store.toggle(alias)
        XCTAssertEqual(added, "已加入收藏夹")
        let all = await service.requests
        XCTAssertEqual(all.map(\.op), ["check", "remove", "add"])
        XCTAssertEqual(all[1].url, link)
        XCTAssertEqual(all[2].url, alias.card.url)
        XCTAssertEqual(all[2].title, "名字")

        await service.fail("保存失败")
        let failed = await store.toggle(alias)
        XCTAssertEqual(failed, "保存失败")
        XCTAssertEqual(store.mark(for: alias)?.saved, alias.card.url)
        XCTAssertFalse(store.isWriting)

        store.unwatch(alias)
        XCTAssertNil(store.mark(for: alias))
        let ignored = await store.toggle(card("file:///x"))
        XCTAssertNil(ignored)
    }

    func testATitleThatRepeatsTheAddressKeepsOnlyTheCleanedOne() async throws {
        let service = MockFavorites()
        let store = FavoritesStore(service: service)
        let bare = card(link + "#token", title: link + "#token")
        store.watch(bare)
        try await waitForMark(store, bare)
        _ = await store.toggle(bare)
        let title = await service.requests.last?.title
        XCTAssertEqual(title, link)
    }

    func testRequestsRunInOrderAndASecondEditIsRefused() async throws {
        let service = MockFavorites()
        let store = FavoritesStore(service: service)
        async let list: Void = store.refresh()
        try await Task.sleep(for: .milliseconds(5))
        async let first = store.edit(FavoriteRequest(op: "rename", folder: 5, name: "名称"))
        try await Task.sleep(for: .milliseconds(5))
        let second = await store.edit(FavoriteRequest(op: "clear"))
        XCTAssertNotNil(second)
        let result = await first
        await list
        XCTAssertNil(result)
        let ops = await service.requests.map(\.op)
        XCTAssertEqual(ops, ["list", "rename"])
    }

    func testAFailedRequestKeepsTheList() async throws {
        let service = MockFavorites()
        let store = FavoritesStore(service: service)
        await store.refresh()
        let book = store.book
        XCTAssertNotNil(book)
        await service.fail("已经有同名分类了")
        let error = await store.edit(FavoriteRequest(op: "create", name: "画图"))
        XCTAssertEqual(error, "已经有同名分类了")
        let refreshError = await store.refresh()
        XCTAssertEqual(refreshError, "已经有同名分类了")
        XCTAssertTrue(store.loadFailed)
        XCTAssertEqual(store.book, book)
        await service.fail(nil)
        await store.refresh()
        XCTAssertFalse(store.loadFailed)
    }

    func testBridgeAnswerIsReadAndABridgeErrorThrows() async throws {
        let good = PythonFavoritesService(runtime: RawRuntime(answer: #"{"ok":true,"data":\#(MockFavorites.bookJSON)}"#))
        let reply = try await good.run(FavoriteRequest(op: "list"))
        XCTAssertEqual(reply.book?.items.count, 2)
        let bad = PythonFavoritesService(runtime: RawRuntime(answer: #"{"ok":false,"code":"x","error":"y"}"#))
        do {
            _ = try await bad.run(FavoriteRequest(op: "list"))
            XCTFail("expected an error")
        } catch {}
    }

    func testListIsFilteredAndSorted() throws {
        let book = try JSONDecoder().decode(FavoriteBook.self, from: Data(MockFavorites.bookJSON.utf8))
        func urls(_ folder: Int?, _ search: String, _ order: FavoriteOrder = .recent) -> [String] {
            book.filtered(folder: folder, search: search, order: order).map(\.url)
        }
        XCTAssertEqual(urls(nil, " "), [link, other])
        XCTAssertEqual(urls(nil, "", .oldest), [other, link])
        XCTAssertEqual(urls(nil, "", .platform), [link, other])
        for query in [" 猫 ", "画图", "ALIce", "B站", "watch/1"] {
            XCTAssertEqual(urls(nil, query), [link], query)
            XCTAssertEqual(urls(0, query), [], query)
        }
        XCTAssertEqual(urls(5, ""), [link])
        XCTAssertEqual(book.bytes, 4_294_967_296)
        XCTAssertEqual(book.counts, [0: 1, 5: 1])
        XCTAssertEqual(book.folders.map(\.name), ["未分类", "画图"])
    }

    func testNamesAreCheckedBeforeSaving() throws {
        let book = try JSONDecoder().decode(FavoriteBook.self, from: Data(MockFavorites.bookJSON.utf8))
        for bad in ["  ", " 全部", "未分类", " 画图 ", String(repeating: "a", count: 41)] {
            XCTAssertFalse(book.isValidFolderName(bad), bad)
        }
        XCTAssertTrue(book.isValidFolderName("画图", renaming: 5))
        XCTAssertTrue(book.isValidFolderName(String(repeating: "🌈", count: 40)))
        XCTAssertTrue(FavoriteBook.isValidTitle(String(repeating: "字", count: 200)))
        XCTAssertFalse(FavoriteBook.isValidTitle(String(repeating: "字", count: 201)))
    }
}
