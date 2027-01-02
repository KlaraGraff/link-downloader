import CoreKit
import XCTest
@testable import LinkDownloader

@MainActor
final class EpisodeListTests: XCTestCase {
    private func sheet(_ kind: String = "抖音收藏", platform: String = "抖音", source: String = "dyfav:all",
                       isPrivate: Bool = true, next: Int = 2) -> PlaylistSheet {
        var sheet = PlaylistSheet(key: "k", kind: kind, title: "t", platform: platform, entries: [work(1)], activeSource: source, sources: [
            EpisodeSource(key: source, label: "视频", count: 9, kind: "视频"), EpisodeSource(key: "other", label: "音乐", count: 0, kind: "音乐"),
        ])
        sheet.extra.isPrivate = isPrivate
        sheet.extra.cursor = cursor(next)
        return sheet
    }

    private func work(_ n: Int) -> EpisodeEntry { EpisodeEntry(index: n - 1, url: "https://example.invalid/\(n)", title: "\(n)") }
    private func cursor(_ next: Int, _ more: String = "") -> EpisodeCursor { EpisodeCursor(json: #"{"next":\#(next),"total":9\#(more)}"#)! }
    private func page(_ n: Int, next: Int, _ more: String = "") -> EpisodeListPage {
        EpisodeListPage(entries: [work(n)], cursor: cursor(next, more))
    }

    private func list(_ sheet: PlaylistSheet, _ service: ListStub) -> EpisodeList {
        EpisodeList(sheet: sheet, service: service, pause: { _ in try Task.checkCancellation() })
    }

    private func wait(_ done: () -> Bool) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(done())
    }

    func testReadsOnePageOrAllOfThem() async {
        let service = ListStub(pages: [page(2, next: 3), page(3, next: 4), page(4, next: 0)])
        let list = list(sheet(), service)
        XCTAssertEqual(list.progressTotal, 9)
        list.read(.page)
        await wait { !list.isReading }
        XCTAssertEqual(list.sheet.entries.count, 2)
        list.read(.all)
        await wait { !list.isReading }
        XCTAssertEqual(list.sheet.entries.map(\.title), ["1", "2", "3", "4"])
        XCTAssertEqual(list.cursor?.next, 0)
        XCTAssertEqual(list.message, "")
    }

    func testAPageThatArrivesAfterAStopIsDropped() async {
        let service = ListStub(pages: [page(2, next: 3)], holds: true)
        let list = list(sheet(), service)
        list.read(.all)
        await wait { service.isWaiting }
        list.stop()
        XCTAssertEqual(list.message, "已停止")
        service.letGo()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(list.sheet.entries.count, 1)
        XCTAssertEqual(list.message, "已停止")
        XCTAssertFalse(list.isReading)
    }

    func testAChangedLoginClearsThePrivateList() async {
        let service = ListStub(pages: [])
        service.failure = EpisodeListError(message: "登录已更换", loginChanged: true)
        let list = list(sheet(), service)
        list.read(.page)
        await wait { list.closedMessage != nil }
        XCTAssertEqual(list.closedMessage, "登录已更换")
        XCTAssertTrue(list.sheet.entries.isEmpty)
        XCTAssertTrue(list.sheet.sources.isEmpty)
        XCTAssertNil(list.cursor)
        let confirmed = await list.confirmAccount()
        XCTAssertFalse(confirmed)
    }

    func testOtherFailuresKeepWhatWasRead() async {
        let service = ListStub(pages: [])
        service.failure = EpisodeListError(message: "网络不通")
        let list = list(sheet(), service)
        list.read(.page)
        await wait { !list.isReading }
        XCTAssertEqual(list.message, "网络不通")
        XCTAssertEqual(list.sheet.entries.count, 1)
        await list.switchSource(to: "other")
        XCTAssertEqual(list.message, "读取列表失败：网络不通")
        XCTAssertEqual(list.source, "dyfav:all")
    }

    func testGoingBackToAPrivateSourceChecksTheLoginAgain() async {
        let service = ListStub(pages: [])
        let list = list(sheet(), service)
        await list.switchSource(to: "other")
        XCTAssertTrue(list.isSongs)
        XCTAssertEqual(service.verified, 0)
        await list.switchSource(to: "dyfav:all")
        XCTAssertEqual(service.verified, 1)
        XCTAssertEqual(list.sheet.entries.count, 1)
        XCTAssertEqual(list.cursor?.next, 2)
        service.failure = EpisodeListError(message: "登录已更换", loginChanged: true)
        let confirmed = await list.confirmAccount()
        XCTAssertFalse(confirmed)
        XCTAssertEqual(list.closedMessage, "登录已更换")
    }

    func testASourceThatOpensAfterTheListWasClosedIsDropped() async {
        let service = ListStub(pages: [], holds: true)
        let list = list(sheet("快手主页", platform: "快手", source: "ks:1", isPrivate: false), service)
        let opening = Task { await list.switchSource(to: "other") }
        await wait { service.isWaiting }
        list.close()
        XCTAssertFalse(list.isBusy)
        service.letGo()
        await opening.value
        XCTAssertEqual(list.source, "ks:1")
        XCTAssertEqual(list.sheet.entries.count, 1)
        XCTAssertFalse(list.isBusy)
    }

    func testClosingAPrivateListLeavesNothingWhileAPageIsRead() async {
        let service = ListStub(pages: [page(2, next: 3)], holds: true)
        let list = list(sheet(), service)
        list.read(.all)
        await wait { service.isWaiting }
        list.close()
        XCTAssertEqual(list.sheet.key, "", "the sheet that keeps the page open in Python is gone at once")
        service.letGo()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(list.sheet.entries.isEmpty)
        XCTAssertTrue(list.sheet.sources.isEmpty)
    }

    func testASeriesPageIsKeptByPythonFirst() async {
        let service = ListStub(pages: [page(2, next: 3, #","quick_pause":true,"note":"有集号 2 / 9 集""#), page(3, next: 4)])
        let list = list(sheet("短剧", platform: "快手", source: "ksseries:1", isPrivate: false), service)
        list.read(.quick)
        await wait { !list.isReading }
        XCTAssertEqual(list.message, "有集号 2 / 9 集。快速查找已暂停，可再次快速查找或点「读取剩余全部」")
        XCTAssertEqual(service.accepted, [2])
        service.accepts = false
        list.read(.page)
        await wait { !list.isReading }
        XCTAssertEqual(list.sheet.entries.count, 2)
        XCTAssertEqual(list.message, "选集进度已变化，已保留读到的作品，请重新打开选集")
    }

    func testAnAnswerWithoutANewPageStopsTheSeries() async {
        let service = ListStub(pages: [page(2, next: 2)])
        let list = list(sheet("短剧", platform: "快手", source: "ksseries:1", isPrivate: false), service)
        list.read(.all)
        await wait { !list.isReading }
        XCTAssertEqual(list.sheet.entries.count, 1)
        XCTAssertEqual(list.message, "快手未返回新的一页，已保留读到的作品，请稍后重试")
        XCTAssertTrue(service.accepted.isEmpty)
    }

    func testAPassedHumanCheckIsTakenOverBeforeTheButtonGoes() async throws {
        let service = ListStub(pages: [])
        var sheet = sheet("快手主页", platform: "快手", source: "ks:1", isPrivate: false)
        sheet.extra.cursor = cursor(0, #","verify":"https://www.kuaishou.com/profile/a""#)
        let list = list(sheet, service)
        service.failure = EpisodeListError(message: "没有读到验证的结果")
        try? await list.humanCheckDone(site: "kuaishou.com", cookiesByDomain: [:])
        XCTAssertEqual(list.cursor?.verifyURL, "https://www.kuaishou.com/profile/a")
        service.failure = nil
        try await list.humanCheckDone(site: "kuaishou.com", cookiesByDomain: ["kuaishou.com": ["did": "1"]])
        XCTAssertEqual(service.checkedPage, "https://www.kuaishou.com/profile/a")
        XCTAssertEqual(list.cursor?.verifyURL, "")
        XCTAssertTrue(LoginViewModel.usesDesktopPage("douyin.com"))
        XCTAssertFalse(LoginViewModel.usesDesktopPage("douyin.com", verifying: URL(string: "https://m.douyin.com/")))
    }

    func testRowsAreNamedAsOnAndroid() {
        func row(_ title: String, no: Int = 0, episode: String = "", paid: Bool = false) -> EpisodeEntry {
            var entry = EpisodeEntry(index: 4, url: "u\(no)", title: title, episodeNumber: no)
            entry.extra.episode = episode
            entry.extra.isPaid = paid
            return entry
        }
        XCTAssertEqual(EpisodeRows.title(of: row("甲"), kind: "视频"), "5. 甲")
        XCTAssertEqual(EpisodeRows.title(of: row("甲", no: 2), kind: "短剧"), "甲")
        XCTAssertEqual(EpisodeRows.title(of: row("甲 第2集 第12集", no: 2, episode: "第02集"), kind: "短剧"), "第02集 甲 第12集")
        XCTAssertEqual(EpisodeRows.title(of: row("P3 乙"), kind: "分P"), "P3 乙")
        XCTAssertEqual(EpisodeRows.heading("课程 p1 P10", episode: "第02集 P001"), "第02集 P001 课程 P10")
        XCTAssertEqual(EpisodeRows.heading("第02集", episode: "第02集"), "第02集")
        XCTAssertEqual(EpisodeRows.paidPart([row("a", no: 1), row("b", no: 6, paid: true), row("c", no: 7, paid: true), row("d", no: 9, paid: true)]), "第 6～7、9 集")
        XCTAssertEqual(EpisodeRows.paidPart([row("b", paid: true)]), "有 1 个")
        XCTAssertEqual(EpisodeRows.paidPart([row("b")]), "")
    }

    func testACatalogFileMustBeShortText() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("选集".utf8).write(to: file)
        let text = await KuaishouCatalogFile.text(of: file)
        XCTAssertEqual(text, "选集")
        try Data(repeating: 65, count: KuaishouCatalogFile.maximumBytes + 1).write(to: file)
        let long = await KuaishouCatalogFile.text(of: file)
        XCTAssertNil(long)
        let missing = await KuaishouCatalogFile.text(of: file.appendingPathExtension("x"))
        XCTAssertNil(missing)
    }
}

@MainActor
private final class ListStub: EpisodeListReading {
    private var pages: [EpisodeListPage]
    private let holds: Bool
    private var waiter: CheckedContinuation<Void, Never>?
    var failure: EpisodeListError?
    var accepts = true
    private(set) var verified = 0
    private(set) var checkedPage = ""
    private(set) var accepted: [Int] = []
    var isWaiting: Bool { waiter != nil }

    init(pages: [EpisodeListPage], holds: Bool = false) {
        self.pages = pages
        self.holds = holds
    }

    func letGo() {
        waiter?.resume()
        waiter = nil
    }

    private func check() throws {
        if let failure { throw failure }
    }

    func openSource(key: String, source: String) async throws -> EpisodeListPage {
        if holds { await withCheckedContinuation { waiter = $0 } }
        try check()
        return EpisodeListPage()
    }

    func nextPage(key: String, source: String, cursor: EpisodeCursor, seen: [EpisodeEntry]) async throws -> EpisodeListPage {
        if holds { await withCheckedContinuation { waiter = $0 } }
        try check()
        return pages.removeFirst()
    }

    func acceptSources(key: String, source: String, page: EpisodeListPage) async throws -> [EpisodeSource] { [] }

    func acceptSeriesPage(key: String, source: String, previous: Int, page: EpisodeListPage) async throws -> Bool {
        if accepts { accepted.append(previous) }
        return accepts
    }

    func douyinFavorites() async throws -> PlaylistSheet { PlaylistSheet(key: "", kind: "", title: "") }

    func verifyDouyinFavorites(key: String) async throws {
        try check()
        verified += 1
    }

    func humanCheckDone(site: String, cookiesByDomain: [String: [String: String]], page: String) async throws {
        try check()
        checkedPage = page
    }

    func importKuaishouCatalog(text: String) async throws -> PlaylistSheet { PlaylistSheet(key: "", kind: "", title: "") }
}
