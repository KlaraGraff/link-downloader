import CoreKit
import Foundation
import PanKit
import XCTest
@testable import LinkDownloader

/// Answers the real `LivePanEngine` like the Go engine does, one JSON line per reply.
private final class GoReplies: PanBinaryTransport, @unchecked Sendable {
    typealias Handler = @Sendable (GoReplies, Int64, String, [String: Any]) -> Void
    private let lock = NSLock()
    private var output: (@Sendable (String) -> Void)?
    private var log: [(method: String, params: [String: Any])] = []
    private let handler: Handler

    init(handler: @escaping Handler) { self.handler = handler }

    func start(dataDir: String, downloadDir: String, appVersion: String, keyHex: String, onLine: @escaping @Sendable (String) -> Void) throws {
        output = onLine
        onLine(#"{"event":"ready","data":{"version":"test"}}"#)
    }

    func send(line: String) throws {
        guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let id = (object["id"] as? NSNumber)?.int64Value, let method = object["method"] as? String else { return }
        let params = object["params"] as? [String: Any] ?? [:]
        lock.withLock { log.append((method, params)) }
        handler(self, id, method, params)
    }

    func stop() {}

    func reply(_ id: Int64, _ result: String) { output?(#"{"id":\#(id),"result":\#(result)}"#) }
    func fail(_ id: Int64) { output?(#"{"id":\#(id),"error":"offline"}"#) }

    func calls(_ method: String) -> [[String: Any]] {
        lock.withLock { log.filter { $0.method == method }.map(\.params) }
    }

    func engine() async throws -> LivePanEngine {
        let engine = LivePanEngine(transport: self, configuration: .init(dataDir: "/unused", downloadDir: "/unused"))
        try await engine.start()
        return engine
    }
}

private func entry(_ path: String, folder: Bool = false) -> String {
    let name = path.split(separator: "/").last!
    return #"{"id":"\#(name)","name":"\#(name)","isDir":\#(folder),"size":\#(folder ? -1 : 5),"path":"\#(path)","modTime":0}"#
}

/// The share holds A/keep.txt, A/B/1.mp4, A/B/2.mp4, A/empty and A/unread, which the engine could not read.
private let opened = #"{"sessionId":"s","provider":"mega","title":"A","entries":[\#(entry("A", folder: true))]}"#
private let listA = "[\(entry("A/keep.txt")),\(entry("A/B", folder: true)),\(entry("A/empty", folder: true)),\(entry("A/unread", folder: true))]"
private let tree = #"{"dirs":{"A":\#(listA),"B":[\#(entry("A/B/1.mp4")),\#(entry("A/B/2.mp4"))],"empty":[]},"failed":1}"#
private let wholeTree = tree.replacingOccurrences(of: #""empty":[]},"failed":1"#, with: #""empty":[],"unread":[]}"#)

@MainActor
final class PanSearchAndScanTests: XCTestCase {
    private func openShare(_ handler: @escaping GoReplies.Handler) async throws -> (GoReplies, PanViewModel, PanShareSessionModel) {
        let go = GoReplies { go, id, method, params in
            switch method {
            case "openShare": go.reply(id, opened)
            case "addShareTasks": go.reply(id, #"{"added":[],"errors":[]}"#)
            default: handler(go, id, method, params)
            }
        }
        let vm = PanViewModel(panEngine: try await go.engine(), library: FakeLibrary())
        await vm.openShare(link: PanLink(provider: .mega, url: "https://mega.nz/folder/x", id: "x"))
        return (go, vm, try XCTUnwrap(vm.shares.first))
    }

    private func sentIDs(_ go: GoReplies) -> [String] {
        (go.calls("addShareTasks").last?["entries"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    func testSearchPutsFilesUnderTheirOwnFolderAndSendsOnlyWhatIsTicked() async throws {
        let (go, vm, share) = try await openShare { go, id, method, _ in
            if method == "listTree" { go.reply(id, tree) }
            if method == "listDir" { go.reply(id, "[\(entry("A/unread/late.mp4"))]") }
        }
        await vm.searchInShare(shareID: share.id, query: "mp4")
        XCTAssertEqual(vm.searchHitCount(for: share), 2)
        XCTAssertEqual(share.treeSearchNote, "部分目录扫描失败")
        await vm.toggleCheck(shareID: share.id, nodeID: "2.mp4")
        await vm.searchInShare(shareID: share.id, query: "")
        _ = try await vm.enqueueSelected(shareID: share.id)
        XCTAssertEqual(sentIDs(go), ["keep.txt", "1.mp4", "empty", "unread"])

        // A folder that could not be read can still be opened, and starts like its own tick.
        await vm.toggleCheck(shareID: share.id, nodeID: "unread")
        await vm.toggleExpand(shareID: share.id, nodeID: "unread")
        XCTAssertTrue(vm.visibleNodes(for: share).contains { $0.id == "A" })
        await vm.toggleCheck(shareID: share.id, nodeID: "B")
        await vm.toggleCheck(shareID: share.id, nodeID: "B")
        _ = try await vm.enqueueSelected(shareID: share.id)
        XCTAssertEqual(sentIDs(go), ["keep.txt", "empty"])

        // Everything is read now: no second scan, and no old error.
        await vm.searchInShare(shareID: share.id, query: "late")
        XCTAssertEqual(vm.searchHitCount(for: share), 1)
        XCTAssertEqual(share.treeSearchNote, "")
        XCTAssertEqual(go.calls("listTree").count, 1)
    }

    func testFolderUntickedBeforeTheSearchStaysOut() async throws {
        let (go, vm, share) = try await openShare { go, id, method, _ in
            if method == "listTree" { go.reply(id, tree) }
        }
        await vm.toggleCheck(shareID: share.id, nodeID: "A")
        await vm.searchInShare(shareID: share.id, query: "mp4")
        XCTAssertEqual(vm.pickedEntries(for: share), [])
        await vm.selectOnlySearchMatches(shareID: share.id)
        _ = try await vm.enqueueSelected(shareID: share.id)
        XCTAssertEqual(sentIDs(go), ["B"]) // every file in B is ticked
    }

    /// `PanShareCardView` cancels the running search when another letter is typed.
    func testTypingDuringAScanStillFindsFilesAndReadsTheShareOnce() async throws {
        let (go, vm, share) = try await openShare { go, id, method, _ in
            guard method == "listTree" else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { go.reply(id, wholeTree) }
        }
        let first = Task { await vm.searchInShare(shareID: share.id, query: "m") }
        try await Task.sleep(for: .milliseconds(100))
        first.cancel()
        await vm.searchInShare(shareID: share.id, query: "mp4")

        XCTAssertEqual(vm.searchHitCount(for: share), 2)
        XCTAssertTrue(vm.visibleNodes(for: share).contains { $0.id == "1.mp4" })
        XCTAssertFalse(share.isSearchingTree)
        XCTAssertEqual(go.calls("listTree").count, 1)
    }

    func testSearchAfterAFailedScanReadsTheFoldersAgain() async throws {
        let (go, vm, share) = try await openShare { go, id, method, _ in
            guard method == "listTree" else { return }
            switch go.calls(method).count {
            case 1: go.fail(id) // the whole request
            case 2: go.reply(id, #"{"dirs":{},"failed":1}"#) // how the engine reports unreadable folders
            default: go.reply(id, tree)
            }
        }
        await vm.searchInShare(shareID: share.id, query: "m")
        XCTAssertTrue(share.treeSearchNote.hasPrefix("部分目录扫描失败"))
        await vm.searchInShare(shareID: share.id, query: "mp")
        XCTAssertTrue(share.treeSearchNote.hasPrefix("部分目录扫描失败"))
        await vm.searchInShare(shareID: share.id, query: "mp4")
        XCTAssertEqual(vm.searchHitCount(for: share), 2)
        XCTAssertEqual(go.calls("listTree").count, 3)
        await vm.searchInShare(shareID: share.id, query: "")
        XCTAssertEqual(share.treeSearchNote, "")
    }

    func testAShareTooBigToReadIsNotReadAgainOnEveryLetter() async throws {
        let (go, vm, share) = try await openShare { go, id, method, _ in
            if method == "listTree" { go.reply(id, #"{"dirs":{"A":\#(listA)},"truncated":true}"#) }
        }
        await vm.searchInShare(shareID: share.id, query: "kee")
        XCTAssertEqual(share.treeSearchNote, "文件太多，只搜了前 2 万个")
        await vm.searchInShare(shareID: share.id, query: "keep")
        XCTAssertEqual(vm.searchHitCount(for: share), 1)
        XCTAssertEqual(go.calls("listTree").count, 1)
        XCTAssertEqual(share.treeSearchNote, "文件太多，只搜了前 2 万个")
        await vm.searchInShare(shareID: share.id, query: "")
        XCTAssertEqual(share.treeSearchNote, "")
    }

    /// The engine answers a stopped scan with what it has read, and the next scan goes on behind it.
    func testStoppedTelegramScanKeepsWhatWasRead() async throws {
        let page: @Sendable (ClosedRange<Int>, Int) -> String = { ids, loaded in
            let items = ids.reversed().map { #"{"id":"\#($0)","msgId":\#($0),"kind":"video","name":"\#($0).mp4","title":"\#($0)","size":1,"date":1}"# }
            return #"{"kind":"video","items":[\#(items.joined(separator: ","))],"loaded":\#(loaded),"total":6,"done":\#(loaded == 6)}"#
        }
        let go = GoReplies { go, id, method, params in
            switch method {
            case "tgOpen": go.reply(id, #"{"sessionId":"s","url":"https://t.me/c","kind":"channel","title":"c","counts":{"video":6}}"#)
            case "tgScan":
                switch params["limit"] as? Int {
                case 100: go.reply(id, page(5...6, 2))
                case 300: go.reply(id, page(1...2, 6))
                default: break // still reading, until it is stopped
                }
            case "cancel": go.reply((params["request"] as? NSNumber)?.int64Value ?? 0, page(3...4, 4))
            default: break
            }
        }
        let vm = TelegramViewModel(panEngine: try await go.engine())
        try await vm.openChannel(url: "https://t.me/c")
        try await vm.scan(kind: .video, limit: 100)
        vm.startScan(kind: .video, limit: 200)
        for _ in 0..<100 where go.calls("tgScan").count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        vm.stopScan()
        for _ in 0..<100 where vm.itemsByKind[.video]?.count != 4 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(vm.itemsByKind[.video]?.map(\.id), ["6", "5", "4", "3"])
        XCTAssertFalse(vm.isScanning)
        XCTAssertNil(vm.errorMessage)
        try await vm.scan(kind: .video, limit: 300)
        XCTAssertEqual(vm.itemsByKind[.video]?.map(\.id), ["6", "5", "4", "3", "2", "1"])
    }
}
