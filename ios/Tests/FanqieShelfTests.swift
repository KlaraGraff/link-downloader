import CoreKit
import XCTest
@testable import LinkDownloader

private actor ShelfRuntime: PythonRuntime {
    private(set) var calls: [String] = []
    private let answers: [String: String]

    init(_ answers: [String: String]) { self.answers = answers }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { throw PythonBridgeError.cancelled }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "", ytdlpVersion: "", extractorCount: 0, preloadDurationMs: 0, isReady: false)
    }
    func call(function: String, argsJSON: String) async throws -> String {
        calls.append("\(function) \(argsJSON)")
        guard let answer = answers[function] else { throw PythonBridgeError.cancelled }
        return answer
    }
}

/// Answers only when the test says so.
@MainActor
private final class SlowShelf: FanqieShelfReading {
    private var shelves: [CheckedContinuation<Result<FanqieShelf, FanqieShelfFailure>, Never>] = []
    private var checks: [CheckedContinuation<Bool, Never>] = []
    private(set) var refreshes: [Bool] = []
    private(set) var accounts: [String] = []

    func shelf(refresh: Bool) async -> Result<FanqieShelf, FanqieShelfFailure> {
        refreshes.append(refresh)
        return await withCheckedContinuation { shelves.append($0) }
    }

    func isCurrent(account: String) async -> Bool {
        accounts.append(account)
        return await withCheckedContinuation { checks.append($0) }
    }

    func answerShelf(_ result: Result<FanqieShelf, FanqieShelfFailure>) async {
        while shelves.isEmpty { await Task.yield() }
        shelves.removeFirst().resume(returning: result)
    }

    func answerCheck(_ isCurrent: Bool) async {
        while checks.isEmpty { await Task.yield() }
        checks.removeFirst().resume(returning: isCurrent)
    }

    func waitForCheck() async {
        while checks.isEmpty { await Task.yield() }
    }

    func waitForReads(_ count: Int) async {
        while shelves.count < count { await Task.yield() }
    }
}

@MainActor
final class FanqieShelfTests: XCTestCase {
    private let first = FanqieBook(title: "Moon", url: "https://fanqienovel.com/page/1", group: "", cover: "")
    private let second = FanqieBook(title: "Sun", url: "https://fanqienovel.com/page/2", group: "Night sky", cover: "")
    private let third = FanqieBook(title: "Star", url: "https://fanqienovel.com/page/3", group: "Other", cover: "")
    private var shelf: FanqieShelf { FanqieShelf(account: "a1", books: [first, second, third], skipped: 1) }

    private func loaded() async -> (FanqieShelfViewModel, SlowShelf) {
        let service = SlowShelf()
        let model = FanqieShelfViewModel(service: service)
        async let load: Void = model.load()
        await service.answerShelf(.success(shelf))
        await load
        return (model, service)
    }

    // MARK: - Answers of the shared code

    func testReadsBooksAndSkippedCount() async {
        let runtime = ShelfRuntime(["fanqie_shelf": """
        {"ok":true,"data":{"account":"a1","skipped":1,"books":[
        {"title":"Moon","url":"https://fanqienovel.com/page/1","group":"","cover":""},
        {"title":"Sun","url":"https://fanqienovel.com/page/2","group":"Night sky","cover":""},
        {"title":"Star","url":"https://fanqienovel.com/page/3","group":"Other","cover":""}]}}
        """])
        let result = await PythonFanqieShelfService(runtime: runtime).shelf(refresh: true)
        XCTAssertEqual(result, .success(shelf))
        let calls = await runtime.calls
        XCTAssertEqual(calls, [#"fanqie_shelf {"refresh":true}"#])
    }

    func testFailuresKeepWhatTheUserHasToDo() async {
        let cases: [(String, FanqieShelfFailure)] = [
            (#"{"ok":true,"data":{"error":"E","login":true,"verify":false}}"#, FanqieShelfFailure(message: "E", needsLogin: true)),
            (#"{"ok":true,"data":{"error":"E","login":false,"verify":true}}"#, FanqieShelfFailure(message: "E", needsVerification: true)),
            (#"{"ok":true,"data":{"error":"E"}}"#, FanqieShelfFailure(message: "E")),
            (#"{"ok":false,"code":"x","error":"internal"}"#, FanqieShelfFailure(message: "读取书架失败，请稍后重试")),
            ("no json", FanqieShelfFailure(message: "读取书架失败，请稍后重试"))
        ]
        for (answer, failure) in cases {
            let result = await PythonFanqieShelfService(runtime: ShelfRuntime(["fanqie_shelf": answer])).shelf(refresh: false)
            XCTAssertEqual(result, .failure(failure), answer)
        }
    }

    func testAnUnreadableAccountCheckCountsAsChanged() async {
        for (answer, expected) in [(#"{"ok":true,"data":{"current":true}}"#, true), (#"{"ok":true,"data":{"current":false}}"#, false),
                                   (#"{"ok":false,"error":"x"}"#, false)] {
            let isCurrent = await PythonFanqieShelfService(runtime: ShelfRuntime(["fanqie_shelf_current": answer])).isCurrent(account: "a1")
            XCTAssertEqual(isCurrent, expected, answer)
        }
    }

    // MARK: - Search and groups

    func testSearchLooksAtTitlesAndGroupsInsideTheChosenGroup() {
        XCTAssertEqual(shelf.groups, ["Night sky", "Other", ""])
        XCTAssertEqual(shelf.books(matching: " moon ", in: nil), [first])
        XCTAssertEqual(shelf.books(matching: "NIGHT", in: nil), [second])
        XCTAssertEqual(shelf.books(matching: "", in: ""), [first])
        XCTAssertEqual(shelf.books(matching: "moon", in: "Other"), [])
        XCTAssertEqual(shelf.books(matching: "", in: nil), shelf.books)
    }

    // MARK: - Page state

    func testAnOlderReadNeverReplacesANewerOne() async {
        let service = SlowShelf()
        let model = FanqieShelfViewModel(service: service)
        async let old: Void = model.load()
        await service.waitForReads(1)
        async let new: Void = model.load(refresh: true)
        await service.waitForReads(2)
        await service.answerShelf(.failure(FanqieShelfFailure(message: "old")))
        await old
        XCTAssertEqual(model.state, .loading)
        await service.answerShelf(.success(shelf))
        await new
        XCTAssertEqual(model.state, .ready(shelf))
        XCTAssertEqual(service.refreshes, [false, true])
    }

    func testSubmitsInShelfOrderAlsoWhatTheSearchHides() async {
        let (model, service) = await loaded()
        model.toggle(third)
        model.toggle(second)
        model.toggle(first)
        model.toggle(second)
        model.query = "star"
        async let urls = model.submit()
        await service.answerCheck(true)
        let submitted = await urls
        XCTAssertEqual(submitted, [first.url, third.url])
        XCTAssertEqual(service.accounts, ["a1"])
    }

    func testNothingIsAddedAfterTheLoginChanged() async {
        let (model, service) = await loaded()
        model.toggle(first)
        async let urls = model.submit()
        await service.answerCheck(false)
        let submitted = await urls
        XCTAssertNil(submitted)
        XCTAssertEqual(model.state, .failed(FanqieShelfFailure(message: "番茄登录已变化，请重新读取书架")))
    }

    func testNothingIsAddedWhenThePageClosesDuringTheCheck() async {
        let (model, service) = await loaded()
        model.toggle(first)
        async let urls = model.submit()
        await service.waitForCheck()
        model.toggle(second)
        XCTAssertEqual(model.picked, [first.url], "the choice is fixed while it is checked")
        let again = await model.submit()
        XCTAssertNil(again, "one check at a time")
        model.close()
        await service.answerCheck(true)
        let submitted = await urls
        XCTAssertNil(submitted)
    }

    func testAnEmptyChoiceAsksNothing() async {
        let (model, service) = await loaded()
        let submitted = await model.submit()
        XCTAssertNil(submitted)
        XCTAssertEqual(service.accounts, [])
    }

    // MARK: - Login

    func testLoginTakesOnlyTheCookiesOfTheSite() {
        let site = LoginViewModel.fanqiePreset.site
        func cookie(_ domain: String, _ name: String) -> HTTPCookie {
            HTTPCookie(properties: [.domain: domain, .path: "/", .name: name, .value: "v-\(domain)"])!
        }
        let cookies = [cookie(".fanqienovel.com", "sessionid"), cookie("www.fanqienovel.com", "other"),
                       cookie("fanqienovel.com.example.test", "sessionid"), cookie(".douyin.com", "sessionid")]
        let grouped = LoginViewModel.filterAndGroupCookies(cookies, forDomains: LoginViewModel.domains(for: site))
        XCTAssertEqual(grouped, [site: ["sessionid": "v-.fanqienovel.com", "other": "v-www.fanqienovel.com"]])
        XCTAssertEqual(LoginViewModel.keyLoginValues(in: grouped, site: site), ["v-.fanqienovel.com"])
        XCTAssertFalse(LoginViewModel.hasKeyLoginCookie(in: [site: ["sessionid": "", "other": "x"]], site: site))
    }

    func testFanqieIsAKnownLoginSite() {
        XCTAssertTrue(LoginViewModel().websitePresets.contains(LoginViewModel.fanqiePreset))
        XCTAssertEqual(LoginViewModel.customWebLoginPreset(from: "fanqienovel.com"), LoginViewModel.fanqiePreset)
        XCTAssertEqual(LoginViewModel.browserSite(for: LoginViewModel.fanqiePreset, in: []), "fanqienovel.com")
        XCTAssertTrue(LoginViewModel.usesDesktopPage("fanqienovel.com"))
        XCTAssertFalse(LoginViewModel.usesDesktopPage("weibo.com"))
    }

    func testASavedLoginReplacesAnOldWarning() async throws {
        let model = LoginViewModel()
        let preset = LoginViewModel.fanqiePreset
        model.loginCheckResults[preset.site] = LoginCheckResult(state: .bad, text: "expired", offline: false)
        try await model.saveVerifiedCookies(for: preset, cookiesByDomain: [preset.site: ["sessionid": "x"]])
        XCTAssertEqual(model.loginCheckResults[preset.site]?.state, .ok)
    }
}
