import XCTest
@testable import CoreKit

final class EpisodeListServiceTests: XCTestCase {
    private func service(_ answers: [String: String]) -> (PythonParseService, ListRuntime) {
        let runtime = ListRuntime(answers: answers)
        return (PythonParseService(runtime: runtime), runtime)
    }

    func testFavouritesAndTheirNextPage() async throws {
        let (service, runtime) = service([
            "douyin_favorites": #"{"playlist":{"key":"k","kind":"抖音收藏","platform":"抖音","private":true,"source":"dyfav:music","sources":[{"key":"dyfav:music","kind":"音乐","label":"音乐","count":0}],"entries":[{"id":"7","title":"歌","subtitle":"作者","url":"","metadata_only":true}],"posts":{"source":"dyfav:music","next":2,"total":3,"empty":1,"note":""}}}"#,
            "collection_more": #"{"entries":[{"url":"https://example.invalid/2","title":"b","paid":true,"episode":"第02集","no":2}],"posts":{"next":0,"total":3,"note":"完"}}"#,
        ])
        let sheet = try await service.douyinFavorites()
        XCTAssertTrue(sheet.extra.isPrivate)
        XCTAssertEqual(sheet.sources.first?.kind, "音乐")
        XCTAssertTrue(try XCTUnwrap(sheet.entries.first).isOff)
        XCTAssertEqual(sheet.entries.first?.seenKey, "7")
        let cursor = try XCTUnwrap(sheet.extra.cursor)
        let page = try await service.nextPage(key: "k", source: "dyfav:music", cursor: cursor, seen: sheet.entries)
        XCTAssertEqual(page.entries.first?.index, 1)
        XCTAssertEqual(page.entries.first?.extra.episode, "第02集")
        XCTAssertTrue(page.entries.first?.isOff == true)
        XCTAssertEqual(page.cursor?.note, "完")
        XCTAssertFalse(page.hasSources)
        let sent = try XCTUnwrap(runtime.arguments["collection_more"])
        XCTAssertEqual(sent["seen"] as? [String], ["7"])
        XCTAssertEqual((sent["cursor"] as? [String: Any])?["empty"] as? Int, 1, "Python gets its own position back")
    }

    func testSourcesFoundOnAPageAreKeptApart() async throws {
        let (service, runtime) = service([
            "collection_more": #"{"entries":[],"posts":{"next":3,"sources":[{"key":"ksseries:1"}]}}"#,
            "accept_sources": #"{"sources":[{"key":"up","label":"作品","count":1},{"key":"ksseries:1","label":"短剧","count":2}]}"#,
        ])
        let page = try await service.nextPage(key: "k", source: "up", cursor: XCTUnwrap(EpisodeCursor(json: #"{"next":2}"#)), seen: [])
        XCTAssertTrue(page.hasSources)
        XCTAssertFalse(try XCTUnwrap(page.cursor).json.contains("ksseries"))
        let sources = try await service.acceptSources(key: "k", source: "up", page: page)
        XCTAssertEqual(sources.map(\.key), ["up", "ksseries:1"])
        XCTAssertEqual((runtime.arguments["accept_sources"]?["items"] as? [[String: Any]])?.count, 1)
    }

    func testALostLoginIsToldApartFromOtherFailures() async {
        let (service, _) = service(["verify_douyin_favorites": #"{"error":"登录已更换","login_changed":true}"#,
                                    "collection_switch": #"{"error":"网络不通"}"#])
        await expect(EpisodeListError(message: "登录已更换", loginChanged: true)) { try await service.verifyDouyinFavorites(key: "k") }
        await expect(EpisodeListError(message: "网络不通")) { _ = try await service.openSource(key: "k", source: "s") }
    }

    private func expect(_ expected: EpisodeListError, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("no error")
        } catch {
            XCTAssertEqual(error as? EpisodeListError, expected)
        }
    }

    func testAfterAHumanCheckTheButtonIsGone() throws {
        let cursor = try XCTUnwrap(EpisodeCursor(json: #"{"next":0,"verify":"https://www.douyin.com/","note":"要验证"}"#))
        XCTAssertFalse(cursor.verifyURL.isEmpty)
        let after = try XCTUnwrap(cursor.verified(note: "好了"))
        XCTAssertEqual(after.verifyURL, "")
        XCTAssertEqual(after.note, "好了")
    }
}

private final class ListRuntime: PythonRuntime, @unchecked Sendable {
    private let answers: [String: String]
    private let lock = NSLock()
    private var sent: [String: [String: Any]] = [:]
    var arguments: [String: [String: Any]] { lock.withLock { sent } }

    init(answers: [String: String]) { self.answers = answers }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "", ytdlpVersion: "", extractorCount: 0, preloadDurationMs: 0, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        let arguments = try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]
        lock.withLock { sent[function] = arguments ?? [:] }
        return #"{"ok":true,"data":\#(answers[function] ?? "{}")}"#
    }
}
