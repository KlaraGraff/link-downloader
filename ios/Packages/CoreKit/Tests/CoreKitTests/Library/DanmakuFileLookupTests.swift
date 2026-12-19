import XCTest
@testable import CoreKit

final class DanmakuFileLookupTests: XCTestCase {
    private var root: URL!
    private var paths: StoragePaths!
    private var lookup: DanmakuFileLookup!
    private var saver: NativeMediaSaver!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("danmaku-lookup-\(UUID().uuidString)", isDirectory: true)
        paths = StoragePaths.temporary(root: root)
        XCTAssertTrue(paths.documents.path.hasPrefix(FileManager.default.temporaryDirectory.path))   // never real Documents
        saver = NativeMediaSaver(paths: paths, photoLibrary: SystemPhotoLibraryBackend())         // Photos never called here
        try FileManager.default.createDirectory(at: paths.documentsCategoryDir(.danmaku), withIntermediateDirectories: true)
        lookup = DanmakuFileLookup(paths: paths, saver: saver)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Saves the XML the same way `LiveDownloadQueue` does (`saveExtra(... "\(baseName).xml")`).
    @discardableResult
    private func save(_ baseName: String, age: TimeInterval = 0) async throws -> URL {
        let source = root.appendingPathComponent("src-\(UUID().uuidString).xml")
        try Data("<i></i>".utf8).write(to: source)
        let saved = try await saver.saveExtra(fileURL: source, category: .danmaku, filename: "\(baseName).xml")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: saved.path)
        return saved
    }

    // Directory enumeration can return /private/var while the saver uses /var for the same file.
    private func assertSameFile(_ actual: URL?, _ expected: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual?.resolvingSymlinksInPath(), expected.resolvingSymlinksInPath(), file: file, line: line)
    }

    func testFindsByBaseNameAndTitle() async throws {
        let title = "测试: 视频/标题?"
        let base = "\(saver.safeFilename(title, maxLength: 80)) [1080P]"
        let saved = try await save(base)
        assertSameFile(lookup.url(baseName: base), saved)
        assertSameFile(lookup.url(title: title, tag: "1080P"), saved)
        assertSameFile(lookup.url(title: title), saved)                 // no tag: prefix match
        assertSameFile(lookup.url(title: title, tag: "1080P", burned: true), saved)   // falls back to the prefix
        XCTAssertNil(lookup.url(title: "别的视频"))
        XCTAssertNil(lookup.url(baseName: "测试"))
    }

    func testBurnedAndDuplicateNames() async throws {
        let plain = try await save("标题 [720P]", age: 100)
        let burned = try await save("标题 [720P] [弹幕版]", age: 50)
        let again = try await save("标题 [720P]")                       // name taken → "标题 [720P] (2).xml"
        XCTAssertEqual(again.lastPathComponent, "标题 [720P] (2).xml")
        assertSameFile(lookup.url(baseName: "标题 [720P]"), plain)
        assertSameFile(lookup.url(title: "标题", tag: "720P", burned: true), burned)
        assertSameFile(lookup.url(title: "标题"), again)                 // newest wins without a tag
        XCTAssertEqual(DanmakuFileLookup.droppingCopySuffix("a [1] (12)"), "a [1]")
        XCTAssertEqual(DanmakuFileLookup.droppingCopySuffix("a (b)"), "a (b)")
    }

    /// The queue caps titles at 150 UTF-8 bytes: 60 CJK characters (180 bytes) are saved as 50.
    func testLongCJKTitleUsesQueueByteCap() async throws {
        let title = String(repeating: "弹", count: 60)
        let queueTitle = NativeMediaSaver.truncated(saver.safeFilename(title, maxLength: 80), maxUTF8Bytes: 150)
        XCTAssertEqual(queueTitle.count, 50)
        let saved = try await save("\(queueTitle) [1080P] [弹幕版]")
        assertSameFile(lookup.url(title: title, tag: "1080P", burned: true), saved)
        assertSameFile(lookup.url(title: title), saved)
        let item = HistoryItem(id: 4, title: title, platform: "B站", sourceURL: "", savedURI: "photos://y", sizeBytes: 1,
                               quality: "1080P 弹幕版")
        assertSameFile(lookup.url(for: item), saved)
    }

    func testHistoryItem() async throws {
        let burned = try await save("旧标题 [1080P] [弹幕版]")
        let fileVideo = try await save("文件里的 [480P]")
        // Files destination: the saved video's own name; its copy number may differ from the XML's.
        let fromFile = HistoryItem(
            id: 1, title: "改过的名字", platform: "B站", sourceURL: "",
            savedURI: paths.documentsCategoryDir(.video).appendingPathComponent("文件里的 [480P] (3).mp4").absoluteString,
            sizeBytes: 1
        )
        assertSameFile(lookup.url(for: fromFile), fileVideo)
        // Photos destination: renamed in history, original title + "1080P 弹幕版" still find it.
        let fromPhotos = HistoryItem(
            id: 2, title: "改过的名字", platform: "B站", sourceURL: "", savedURI: "photos://abc", sizeBytes: 1,
            originalTitle: "旧标题", quality: "1080P 弹幕版"
        )
        assertSameFile(lookup.url(for: fromPhotos), burned)
        let missing = HistoryItem(id: 3, title: "没有弹幕", platform: "B站", sourceURL: "", savedURI: "photos://x", sizeBytes: 1)
        XCTAssertNil(lookup.url(for: missing))
    }
}
