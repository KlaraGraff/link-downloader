import Foundation
import XCTest
@testable import CoreKit

final class FileNamingTests: XCTestCase {
    private let saver = NativeMediaSaver(paths: .temporary(root: FileManager.default.temporaryDirectory),
                                         playabilityChecker: { _ in true })
    private let today = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 12, day: 29))!

    private func name(
        _ order: [FileNaming.Field], title: String = "今天过得好舒服", tag: String = "1080P", kind: MediaOptionKind = .video,
        author: String = "阿文", workID: String = "BV123", published: String = "20260820", episode: String = "",
        range: TimeRangeSeconds? = nil, burned: Bool = false
    ) -> String {
        TaskNaming(rules: FileNaming(order), kind: kind, author: author, workID: workID, published: published, episode: episode)
            .baseName(title: title, tag: tag, range: range, burned: burned, today: today,
                      clean: { self.saver.safeFilename($0, maxLength: $1) })
    }

    func testOldNamesStayUntilTheRuleIsEdited() {
        XCTAssertEqual(FileNaming(encoded: nil), .legacy)
        XCTAssertEqual(FileNaming(encoded: "legacy"), .legacy)
        XCTAssertEqual(FileNaming.legacy.sample, "今天过得好舒服 [1080P].mp4")
        XCTAssertEqual(FileNaming.legacy.toggling(.author).order, [.title, .quality, .author])
        XCTAssertFalse(FileNaming.legacy.toggling(.author).isLegacy)
        XCTAssertEqual(FileNaming(encoded: "corrupt"), FileNaming([.title]))
        XCTAssertEqual(FileNaming(encoded: "episode,new,title,title").order, [.episode, .title])
    }

    func testEditingKeepsOneFieldAndTheOrder() {
        XCTAssertEqual(FileNaming().toggling(.title), FileNaming())
        let rule = FileNaming([.title, .author, .saved])
        XCTAssertEqual(rule.moving(from: [2], to: 0).order, [.saved, .title, .author])
        XCTAssertEqual(rule.moving(from: [0], to: 3).order, [.author, .saved, .title])
        XCTAssertEqual(rule.moving(from: [7], to: 0), rule)
        XCTAssertEqual(FileNaming(encoded: rule.encoded), rule)
    }

    func testOrderAndMissingParts() {
        let all: [FileNaming.Field] = [.author, .title, .id, .saved, .published, .quality]
        XCTAssertEqual(name(all), "阿文_今天过得好舒服_BV123_20261229_20260820_1080P")
        XCTAssertEqual(name(all, kind: .audio, author: "", workID: "", published: ""), "今天过得好舒服_20261229")
        XCTAssertEqual(name(all, author: "?*", workID: "..", published: ""), "？_今天过得好舒服_20261229_1080P")
        for kind in [MediaOptionKind.audio, .gallery] { XCTAssertEqual(name([.quality], kind: kind), "今天过得好舒服") }
        for tag in ["默认", "动图"] { XCTAssertEqual(name([.quality], tag: tag), "今天过得好舒服") }
        XCTAssertEqual(name([.title], title: "/"), "video")
        XCTAssertEqual(name([.title], title: "../../a"), "a")
    }

    func testEpisodeNumberLeavesTheTitleOnce() {
        let rule: [FileNaming.Field] = [.episode, .title]
        XCTAssertEqual(name(rule), "今天过得好舒服")
        XCTAssertEqual(name(rule, episode: "../非法"), "今天过得好舒服")
        XCTAssertEqual(name(rule, title: "第7集 旅行", episode: "第07集"), "第07集_旅行")
        XCTAssertEqual(name([.title], title: "第7集 旅行", episode: "第07集"), "第7集 旅行")
        XCTAssertEqual(name(rule, title: "第07集", kind: .gallery, episode: "第07集"), "第07集")
        XCTAssertEqual(name(rule, title: "春游 p2 上", episode: "第07集 P02"), "第07集 P02_春游 上")
        XCTAssertEqual(name(rule, title: "春游 p20 上", episode: "P02"), "P02_春游 p20 上")
        XCTAssertEqual(name(rule, title: "-旅行-", episode: "第07集"), "第07集_-旅行-")
    }

    func testClipAndDanmakuMarksStayWithoutTheQuality() {
        let range = TimeRangeSeconds(start: 10, end: 3_690)
        XCTAssertEqual(name([.title], tag: "1080P] [片段 0m10s-1h01m30s", range: range), "今天过得好舒服 [片段 0m10s-1h01m30s]")
        XCTAssertEqual(name([.title, .quality], tag: "1080P] [片段 0m10s-1h01m30s", range: range, burned: true),
                       "今天过得好舒服_1080P [片段 0m10s-1h01m30s] [弹幕版]")
    }

    func testLongNamesKeepEveryPartThroughTheSaver() {
        let range = TimeRangeSeconds(start: 36_000, end: 45_296)
        for (title, author, id) in [(String(repeating: "字", count: 90), String(repeating: "作", count: 80), String(repeating: "😅", count: 60)),
                                    (String(repeating: "t", count: 90), String(repeating: "a", count: 90), String(repeating: "i", count: 90)),
                                    (String(repeating: "👨‍👩‍👧‍👦", count: 40), "a", "b")] {
            for clip in [nil, range] {
                let base = name([.title, .author, .id, .saved, .published, .quality, .episode], title: title, tag: "杜比视界4K60帧",
                                author: author, workID: id, episode: "第07集 P02", range: clip, burned: true)
                XCTAssertTrue(base.contains("_20261229_20260820_杜比视界4K60帧_第07集 P02"), base)
                XCTAssertTrue(base.hasSuffix(" [弹幕版]"))
                for file in ["\(base).mp4", "\(base).zh-Hans-orig.srt", "\(base) [封面].jpg", "\(base) (2).xml"] {
                    XCTAssertEqual(saver.sanitizedFilenameWithExtension(file, defaultExtension: ""), file, "the saver must not cut it")
                }
            }
        }
    }

    func testQueueFixesTheRuleAndNeverOverwritesAFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CoreKit-Naming-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        var prefs = AppPreferences(saveDestination: .files)
        prefs.fileNaming = "episode,title,author"
        let preferences = UserDefaultsPreferencesStore.inMemory()
        await preferences.save(prefs)
        let runtime = NamingRuntime()
        let store = try GRDBDownloadStore(paths: paths)
        let queue = LiveDownloadQueue(
            store: store, progressStore: LiveProgressStore(), pythonRuntime: runtime,
            mediaSaver: NativeMediaSaver(paths: paths, playabilityChecker: { _ in true }), library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
            preferencesStore: preferences, paths: paths, maxConcurrentDownloads: 1)
        var media = ParsedMedia(id: "a", key: "video:parse:1", videoKey: "a", title: "旅行", platform: "测试", sourceURL: "https://example.invalid/a",
                                options: [MediaOption(id: 0, label: "1080P", container: "mp4", tag: "1080P")])
        media.episode = "第07集"
        var ids: [String] = []
        for _ in 0..<2 {
            ids.append(try await queue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags(subtitles: true, cover: true)).id)
        }
        let stored = try await store.fetchTask(id: ids[1])
        XCTAssertEqual(stored?.flags.naming, TaskNaming(rules: FileNaming([.episode, .title, .author]), kind: .video,
                                                        author: "阿文", workID: "BV1", published: "20260820", episode: "第07集"))
        prefs.fileNaming = "title"
        await preferences.save(prefs)   // only for downloads added later
        await runtime.open()
        for _ in 0..<500 where await queue.tasks().contains(where: { $0.status != .done }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        func files(_ category: ExtraFileCategory) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: paths.documentsCategoryDir(category).path).sorted()
        }
        XCTAssertEqual(try files(.video), ["第07集_旅行_阿文 (2).mp4", "第07集_旅行_阿文.mp4"])
        XCTAssertEqual(try files(.subtitles), ["第07集_旅行_阿文 (2).zh.srt", "第07集_旅行_阿文.zh.srt"])
        XCTAssertEqual(try files(.covers), ["第07集_旅行_阿文 (2) [封面].jpg", "第07集_旅行_阿文 [封面].jpg"])
    }
}

/// Downloads wait until `open()`.
private actor NamingRuntime: PythonRuntime {
    private var isOpen = false
    func open() { isOpen = true }
    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "", ytdlpVersion: "", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        let args = try JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any] ?? [:]
        var data: [String: Any] = [:]
        func file(_ name: String) throws -> String {
            let folder = URL(fileURLWithPath: args["out_dir"] as? String ?? "")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appendingPathComponent(name))
            return folder.appendingPathComponent(name).path
        }
        switch function {
        case PythonBridgeFunction.namingFacts:
            data = ["author": "阿文", "workId": "BV1", "published": "20260820", "episode": args["episode"] ?? ""]
        case PythonBridgeFunction.download:
            while !isOpen { try await Task.sleep(nanoseconds: 5_000_000) }
            data = ["files": [try file("v.mp4")], "subs": [["path": try file("s.srt"), "lang": "zh", "ext": "srt"]],
                    "video_key": "a", "title": "旅行", "tag": "1080P", "index": 0, "ext": "mp4"]
        case PythonBridgeFunction.cover:
            data = ["path": try file("c.jpg"), "ext": "jpg"]
        default: break
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: ["ok": true, "data": data]), as: UTF8.self)
    }
}
