import XCTest
@testable import CoreKit

final class PythonLibraryServiceTests: XCTestCase {
    /// An empty answer here made a full history look lost after a relaunch.
    func testReadsThrowWhenTheHistoryCanNotBeRead() async throws {
        func assertEveryReadThrows(_ service: PythonLibraryService, line: UInt = #line) async {
            let reads: [(String, () async throws -> Void)] = [
                ("recent", { _ = try await service.recentDownloads(limit: 12) }),
                ("history", { _ = try await service.searchHistory(query: "", sectionID: nil) }),
                ("parses", { _ = try await service.listParseRecords(query: "", kind: nil, sectionID: nil, limit: 10) }),
                ("counts", { _ = try await service.parseCounts() }),
                ("sections", { _ = try await service.sections() })
            ]
            for (name, read) in reads {
                do {
                    try await read()
                    XCTFail("\(name) did not throw", line: line)
                } catch {}
            }
        }

        await assertEveryReadThrows(PythonLibraryService(runtime: FailingLibraryRuntime(isStarted: false)))
        await assertEveryReadThrows(PythonLibraryService(runtime: FailingLibraryRuntime()))
    }

    func testHistoryParseAndSectionBridging() async throws {
        let mockRuntime = LibraryMockPythonRuntime()
        let service = PythonLibraryService(runtime: mockRuntime)

        // 1. Download history add / search / details / rename / move / delete.
        try await service.recordDownload(
            mediaKey: "BiliBili:BV1GJ",
            optionIndex: 0,
            savedURI: "photos://local-1",
            sizeBytes: 12_345,
            qualitySuffix: "",
            outputs: [SavedOutput(uri: "photos://local-1", role: .image, format: "jpg", number: 1),
                      SavedOutput(uri: "photos://local-2", role: .image, format: "jpg", number: 2)]
        )
        let sent = await mockRuntime.historyAddOutputs
        let rows = try JSONDecoder().decode([SavedOutput].self, from: Data(try XCTUnwrap(sent).utf8))
        XCTAssertEqual(rows.map(\.uri), ["photos://local-1", "photos://local-2"])
        let history = try await service.searchHistory(query: "测试", sectionID: nil)
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history[0].id, 101)
        XCTAssertEqual(history[0].title, "自定义标题")
        XCTAssertEqual(history[0].originalTitle, "原标题")
        XCTAssertEqual(history[0].savedURI, "photos://local-1")
        XCTAssertTrue(history[0].exists)
        // Python writes seconds since 1970, so no time zone is involved.
        XCTAssertEqual(history[0].createdAt, Date(timeIntervalSince1970: 1_700_000_000))

        let recent = try await service.recentDownloads(limit: 1)
        XCTAssertEqual(recent.count, 1)

        let details = try await service.historyDetails(id: 101, mediaInfoJSON: "{\"width\":1920}", locationLabel: "系统相册")
        XCTAssertEqual(details.count, 2)
        XCTAssertEqual(details[0].label, "清晰度")
        XCTAssertEqual(details[0].value, "1080P")
        XCTAssertEqual(details[1].kind, "path")

        try await service.renameHistory(id: 101, title: "新名字")
        try await service.moveHistory(id: 101, sectionID: 3)
        try await service.deleteHistory(id: 101)
        try await service.clearHistory()

        // 2. Parse records add / list / counts / mutate.
        let parseID = try await service.addParseRecord(
            kind: .pan,
            parseKey: "pan:baidu:abc",
            title: "分享合集",
            platform: "百度网盘",
            uploader: "UP",
            sourceURL: "https://pan.baidu.com/s/abc",
            summaryInfo: "3 个文件",
            count: 3,
            sizeBytes: 99_000
        )
        XCTAssertEqual(parseID, 77)

        let parses = try await service.listParseRecords(query: "", kind: .pan, sectionID: nil, limit: 50)
        XCTAssertEqual(parses.count, 1)
        XCTAssertEqual(parses[0].kind, .pan)
        XCTAssertEqual(parses[0].parseKey, "pan:baidu:abc")

        let counts = try await service.parseCounts()
        XCTAssertEqual(counts, ParseRecordCounts(all: 5, video: 3, pan: 2, downloads: 10))

        try await service.renameParseRecord(id: 77, title: "重命名")
        try await service.moveParseRecord(id: 77, sectionID: nil)
        try await service.deleteParseRecord(id: 77)
        try await service.clearParseRecords(kind: .pan)

        // 3. Sections (verifies SQLite 0/1 ints AND booleans decode cleanly).
        let sections = try await service.sections()
        XCTAssertEqual(sections.count, 2)
        XCTAssertTrue(sections[0].isBuiltin)
        XCTAssertFalse(sections[0].isHidden)
        XCTAssertFalse(sections[1].isBuiltin)
        XCTAssertTrue(sections[1].isHidden)

        let createdSecID = try await service.createSection(name: "收藏", iconName: "star", kind: .video)
        XCTAssertEqual(createdSecID, 9)
        try await service.updateSection(id: 9, name: "精选", iconName: "heart")
        try await service.setSectionHidden(id: 1, hidden: true)
        let deletedBuiltin = try await service.deleteSection(id: 1)
        XCTAssertFalse(deletedBuiltin)
        let deletedCustom = try await service.deleteSection(id: 9)
        XCTAssertTrue(deletedCustom)

        // Verify expected bridge functions were invoked.
        let calls = await mockRuntime.calledFunctions
        XCTAssertTrue(calls.contains(PythonBridgeFunction.historyAdd))
        XCTAssertTrue(calls.contains(PythonBridgeFunction.historyList))
        XCTAssertTrue(calls.contains(PythonBridgeFunction.historyDetails))
        XCTAssertTrue(calls.contains(PythonBridgeFunction.parseAdd))
        XCTAssertTrue(calls.contains(PythonBridgeFunction.sectionDelete))
    }

    func testHistoryFindsFilesAfterContainerMoves() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = StoragePaths.temporary(root: root.appendingPathComponent("old"))
        let paths = StoragePaths.temporary(root: root.appendingPathComponent("new"))
        let file = paths.documentsCategoryDir(.video).appendingPathComponent("歌曲 #1.m4a")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: file)

        let saved = old.documentsCategoryDir(.video).appendingPathComponent("歌曲 #1.m4a").absoluteString
        let service = PythonLibraryService(runtime: LibraryMockPythonRuntime(filepath: saved), paths: paths)
        let items = try await service.searchHistory(query: "", sectionID: nil)
        XCTAssertEqual(items.first?.exists, true)
        XCTAssertEqual(items.first.flatMap { URL(string: $0.savedURI) }?.path, file.path)
    }

    func testRemoteErrorEnvelopeThrowsPythonBridgeError() async {
        let errorRuntime = FailingLibraryRuntime()
        let service = PythonLibraryService(runtime: errorRuntime)

        do {
            _ = try await service.createSection(name: "Bad", iconName: "folder", kind: .video)
            XCTFail("Expected PythonBridgeError.remoteError")
        } catch let error as PythonBridgeError {
            XCTAssertEqual(error, .remoteError(code: "db_locked", message: "数据库正忙"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }
}

private actor LibraryMockPythonRuntime: PythonRuntime {
    private(set) var calledFunctions: [String] = []
    private(set) var historyAddOutputs: String?
    private let filepath: String

    init(filepath: String = "photos://local-1") { self.filepath = filepath }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        calledFunctions.append(function)
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]

        switch function {
        case PythonBridgeFunction.historyAdd:
            historyAddOutputs = args["outputs"] as? String
            return "{\"ok\":true,\"data\":null}"

        case PythonBridgeFunction.historyList:
            // Simulate double-encoded JSON string inside envelope (like `android_bridge.py`'s `json.dumps`).
            let inner = """
            [{"id":101,"title":"自定义标题","orig_title":"原标题","platform":"B站","uploader":"UP主","url":"https://b23.tv/x","quality":"1080P","filepath":"\(filepath)","size":12345,"ts":1700000000,"section_id":1,"kind":"video","count":0}]
            """
            let escaped = try String(data: JSONEncoder().encode(inner), encoding: .utf8)!
            return "{\"ok\":true,\"data\":\(escaped)}"

        case PythonBridgeFunction.historyDetails:
            return "{\"ok\":true,\"data\":[[\"清晰度\",\"1080P\",\"text\"],[\"保存位置\",\"系统相册\",\"path\"]]}"

        case PythonBridgeFunction.parseAdd:
            return "{\"ok\":true,\"data\":77}"

        case PythonBridgeFunction.parseList:
            return """
            {"ok":true,"data":[{"id":77,"kind":"pan","pkey":"pan:baidu:abc","title":"分享合集","orig_title":"分享合集","platform":"百度网盘","uploader":"UP","url":"https://pan.baidu.com/s/abc","info":"3 个文件","count":3,"size":99000,"ts":1700000000,"section_id":null}]}
            """

        case PythonBridgeFunction.parseCounts:
            return "{\"ok\":true,\"data\":{\"all\":5,\"video\":3,\"pan\":2,\"downloads\":10}}"

        case PythonBridgeFunction.historySections:
            return """
            {"ok":true,"data":[{"id":1,"name":"B站","icon":"brand_bilibili","platform":"bilibili","builtin":1,"count":12,"kind":"video","hidden":0},{"id":9,"name":"自建","icon":"folder","platform":null,"builtin":false,"count":2,"kind":"video","hidden":true}]}
            """

        case PythonBridgeFunction.sectionCreate:
            return "{\"ok\":true,\"data\":9}"

        case PythonBridgeFunction.sectionDelete:
            let sid = (args["section_id"] as? NSNumber)?.int64Value ?? 0
            return sid == 1 ? "{\"ok\":true,\"data\":false}" : "{\"ok\":true,\"data\":true}"

        default:
            return "{\"ok\":true,\"data\":null}"
        }
    }
}

private actor FailingLibraryRuntime: PythonRuntime {
    private let isStarted: Bool

    init(isStarted: Bool = true) { self.isStarted = isStarted }

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 0, preloadDurationMs: 0, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        guard isStarted else { throw PythonBridgeError.notStarted }
        return "{\"ok\":false,\"code\":\"db_locked\",\"error\":\"数据库正忙\"}"
    }
}
