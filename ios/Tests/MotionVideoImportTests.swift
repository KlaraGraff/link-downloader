import XCTest
@testable import LinkDownloader

@MainActor
final class MotionVideoImportTests: XCTestCase {
    private func files(_ names: String...) -> [MotionVideoSource] {
        names.map { .file(URL(fileURLWithPath: "/nowhere/\($0)")) }
    }

    private func waitUntilDone(_ job: MotionVideoImport) async throws {
        for _ in 0..<500 where job.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(job.isRunning)
    }

    func testClipNames() {
        XCTAssertEqual(MotionVideoExtractor.clipName("IMG_1.HEIC", extension: "mov"), "IMG_1.mov")
        XCTAssertEqual(MotionVideoExtractor.clipName("PXL_1.MP.jpg", extension: "mp4"), "PXL_1.mp4")
        XCTAssertEqual(MotionVideoExtractor.clipName("", extension: "mp4"), "实况视频.mp4")
    }

    func testCopyKeepsTheOriginalAndOnlyLeftoversOfAnEarlierLaunchAreRemoved() async throws {
        let files = FileManager.default
        let parent = files.temporaryDirectory.appendingPathComponent("MotionVideoImportTests-\(UUID().uuidString)")
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: parent) }
        let original = parent.appendingPathComponent("IMG_1.livp")
        try Data("photo".utf8).write(to: original)
        let old = parent.appendingPathComponent("motion-\(UUID().uuidString)-1")
        try files.createDirectory(at: old, withIntermediateDirectories: true)

        let current = try MotionVideoFolder.make(in: parent)
        let copy = current.appendingPathComponent("photo")
        try await MotionVideoExtractor.copy(original, to: copy)
        await MotionVideoFolder.removeLeftovers(in: parent)

        XCTAssertEqual(try Data(contentsOf: copy), Data("photo".utf8))
        XCTAssertTrue(files.fileExists(atPath: original.path))
        XCTAssertFalse(files.fileExists(atPath: old.path))
    }

    func testOnePhotoWithoutAClipDoesNotStopTheOthers() async throws {
        let job = MotionVideoImport()
        job.start(files("a", "b", "c")) { source in
            guard case .file(let url) = source, url.lastPathComponent != "b" else { throw MotionVideoProblem("没有找到实况视频") }
            return (url.lastPathComponent + ".mov", "系统相册")
        }
        try await waitUntilDone(job)
        XCTAssertEqual(job.rows.map(\.isSaved), [true, false, true])
        XCTAssertEqual(job.rows[1].detail, "没有找到实况视频")
        XCTAssertEqual(job.summary, "已提取 2 段视频")
    }

    func testStopKeepsWhatIsSavedAndASecondRunStartsClean() async throws {
        let job = MotionVideoImport()
        job.start(files("a", "b", "c")) { source in
            if case .file(let url) = source, url.lastPathComponent == "a" { return ("a.mov", "系统相册") }
            try await Task.sleep(for: .seconds(60))
            return ("late.mov", "系统相册")
        }
        for _ in 0..<500 where job.rows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        job.stop()
        try await waitUntilDone(job)
        XCTAssertEqual(job.rows.map(\.title), ["a.mov"])
        XCTAssertEqual(job.summary, "已提取 1 段视频，剩余 2 项未处理")

        job.start(files("d")) { _ in ("d.mov", "系统相册") }
        try await waitUntilDone(job)
        XCTAssertEqual(job.summary, "已提取 1 段视频")
    }
}
