import Foundation
import XCTest
@testable import CoreKit

private actor NovelRuntime: PythonRuntime {
    private(set) var calls: [String] = []

    func start() async throws {}
    func preload() async throws -> RuntimeDiagnostics { await diagnostics() }
    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(pythonVersion: "3.13", ytdlpVersion: "test", extractorCount: 1, preloadDurationMs: 1, isReady: true)
    }

    func call(function: String, argsJSON: String) async throws -> String {
        calls.append(function)
        guard function == PythonBridgeFunction.download else { return #"{"ok":true,"data":{}}"# }
        let args = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any])
        let file = URL(fileURLWithPath: try XCTUnwrap(args["out_dir"] as? String)).appendingPathComponent("tmp1.epub")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("book".utf8).write(to: file)
        let data: [String: Any] = ["files": [file.path], "title": "Moon", "tag": "EPUB", "index": 0, "ext": "epub", "fallback": ""]
        return String(decoding: try JSONSerialization.data(withJSONObject: ["ok": true, "data": data]), as: UTF8.self)
    }
}

/// Photos must not be asked for a book.
private struct NoPhotos: PhotoLibraryBackend {
    func saveVideo(at fileURL: URL, originalFilename: String?) async throws -> String { throw MediaSaverError.photoLibraryPermissionDenied }
    func saveImage(at fileURL: URL, originalFilename: String?) async throws -> String { throw MediaSaverError.photoLibraryPermissionDenied }
    func assetExists(localIdentifier: String) async -> Bool { false }
}

final class NovelDownloadTests: XCTestCase {
    func testABookGoesToItsOwnFolderInFilesWithoutVideoExtras() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let runtime = NovelRuntime()
        let queue = LiveDownloadQueue(
            store: try GRDBDownloadStore(paths: paths),
            progressStore: LiveProgressStore(),
            pythonRuntime: runtime,
            mediaSaver: NativeMediaSaver(paths: paths, photoLibrary: NoPhotos(), playabilityChecker: { _ in
                XCTFail("A book is not a video")
                return false
            }),
            library: FakeLibrary(),
            backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: LiveNetGuard(policy: .allow, initialState: .wifi, startMonitor: false),
            preferencesStore: FakePreferencesStore(initial: AppPreferences(saveDestination: .photos)),
            paths: paths
        )
        let media = ParsedMedia(
            id: "novel-1", key: "novel-1", title: "Moon", platform: "番茄小说",
            sourceURL: "https://fanqienovel.com/page/1",
            options: [MediaOption(id: 0, label: "EPUB", container: "epub", tag: "EPUB", kind: .text)]
        )
        let task = try await queue.enqueue(
            media: media, optionIndex: 0, flags: DownloadFlags(subtitles: true, cover: true, danmaku: true)
        )

        let end = Date().addingTimeInterval(5)
        var record: DownloadTaskRecord?
        repeat {
            try await Task.sleep(nanoseconds: 20_000_000)
            record = await queue.tasks().first { $0.id == task.id }
        } while record?.status != .done && record?.status != .failed && Date() < end
        XCTAssertEqual(record?.status, .done, record?.errorMessage ?? "")

        let saved = try XCTUnwrap(record?.savedURI.flatMap(URL.init(string:)))
        XCTAssertEqual(saved.lastPathComponent, "Moon [EPUB].epub")
        XCTAssertEqual(saved.deletingLastPathComponent().lastPathComponent, "小说")
        XCTAssertEqual(try Data(contentsOf: saved), Data("book".utf8))
        let calls = await runtime.calls
        XCTAssertFalse(calls.contains(PythonBridgeFunction.cover))
        XCTAssertFalse(calls.contains(PythonBridgeFunction.description))
    }

    func testTheSavedPlaceDoesNotComplainAboutPhotos() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("tmp.txt")
        try Data("book".utf8).write(to: source)
        let saver = NativeMediaSaver(paths: .temporary(root: root), photoLibrary: NoPhotos())
        for destination in [SaveDestination.photos, .files, .both] {
            let result = try await saver.saveVideo(fileURL: source, suggestedFilename: "Moon.txt", destination: destination)
            XCTAssertEqual(result.locationDescription, "「文件」App / 链接解析下载器/小说")
        }
    }
}
