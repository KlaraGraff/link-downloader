import XCTest
@testable import CoreKit

final class HistoryRemovalTests: XCTestCase {
    private var root: URL!
    private var paths: StoragePaths!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CoreKit-Removal-\(UUID().uuidString)")
        paths = .temporary(root: root)
        try FileManager.default.createDirectory(at: paths.documentsCategoryDir(.video), withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func file(_ name: String) throws -> URL {
        let url = paths.documentsCategoryDir(.video).appendingPathComponent(name)
        try Data("video".utf8).write(to: url)
        return url
    }

    private func item(_ id: Int64, _ uri: String, count: Int = 0, saved: Date = Date()) -> HistoryItem {
        HistoryItem(id: id, title: "t\(id)", platform: "X", sourceURL: "", savedURI: uri, sizeBytes: 1, createdAt: saved, itemCount: count)
    }

    private func run(_ items: [HistoryItem], pick: [Int64], outputs: [Int64: [SavedOutput]] = [:], photos: MockPhotos,
                     originals: Bool = true) async throws -> (HistoryRemovalPlan, HistoryRemovalOutcome, Set<Int64>) {
        let library = FakeLibrary(history: items, outputs: outputs)
        let remover = HistoryRemover(library: library, photos: photos, paths: paths)
        let plan = try await remover.plan(for: items.filter { pick.contains($0.id) })
        let outcome = await remover.remove(plan, originals: originals)
        return (plan, outcome, Set(await library.recentDownloads(limit: 100).map(\.id)))
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func testDeletesOnlyThePickedOriginals() async throws {
        let picked = try file("a.mp4"), copy = try file("b.mp4"), other = try file("c.mp4")
        let photos = MockPhotos(["1", "2", "3", "9"])
        let items = [item(1, picked.absoluteString), item(2, "photos://1"), item(3, "photos://2", count: 2),
                     item(4, other.absoluteString), item(5, "photos://9")]
        let (plan, outcome, left) = try await run(items, pick: [1, 2, 3], outputs: [
            2: [SavedOutput(uri: "photos://1", role: .main, format: "mp4"), SavedOutput(uri: copy.absoluteString, role: .copy, format: "mp4")],
            3: [SavedOutput(uri: "photos://2", role: .image, format: "jpg", number: 1), SavedOutput(uri: "photos://3", role: .image, format: "jpg", number: 2)]
        ], photos: photos)
        XCTAssertEqual(plan.filesOnlyCount, 1)
        XCTAssertEqual(outcome.removedCount, 3)
        XCTAssertTrue(outcome.kept.isEmpty)
        XCTAssertEqual(left, [4, 5])
        let batches = await photos.batches
        XCTAssertEqual(batches, [["1", "2", "3"]])   // one system question for all of them
        XCTAssertFalse(exists(picked)); XCTAssertFalse(exists(copy)); XCTAssertTrue(exists(other))
    }

    func testRecordOnlyLeavesOriginalsAndNeverAsksPhotos() async throws {
        let url = try file("a.mp4"), photos = MockPhotos(["1"])
        let (_, outcome, left) = try await run([item(1, url.absoluteString), item(2, "photos://1")], pick: [1, 2],
                                               photos: photos, originals: false)
        XCTAssertEqual(outcome.removedCount, 2)
        XCTAssertTrue(left.isEmpty)
        XCTAssertTrue(exists(url))
        let asked = await photos.askedForAccess
        XCTAssertFalse(asked)
    }

    func testCancelOrNoAccessTouchesNothing() async throws {
        for (photos, stop) in [(MockPhotos(["1"], failure: PhotoDeletionCancelled()), HistoryRemovalOutcome.Stop.cancelled),
                               (MockPhotos(["1"], access: .denied), .noPhotoAccess)] {
            let url = try file("a.mp4")
            let (_, outcome, left) = try await run([item(1, url.absoluteString), item(2, "photos://1")], pick: [1, 2], photos: photos)
            XCTAssertEqual(outcome.stopped, stop)
            XCTAssertEqual(outcome.removedCount, 0)
            XCTAssertEqual(left, [1, 2])
            XCTAssertTrue(exists(url))
        }
    }

    func testFailedPhotosDeleteKeepsThoseRecordsAndTheirCopies() async throws {
        let copy = try file("copy.mp4"), only = try file("only.mp4")
        let (_, outcome, left) = try await run([item(1, "photos://1"), item(2, only.absoluteString)], pick: [1, 2], outputs: [
            1: [SavedOutput(uri: "photos://1", role: .main, format: "mp4"), SavedOutput(uri: copy.absoluteString, role: .copy, format: "mp4")]
        ], photos: MockPhotos(["1"], failure: CocoaError(.fileWriteUnknown)))
        XCTAssertEqual(outcome.kept.map(\.id), [1])
        XCTAssertEqual(left, [1])
        XCTAssertTrue(exists(copy)); XCTAssertFalse(exists(only))
    }

    func testMissingOrProtectedPhotos() async throws {
        let all = [item(1, "photos://gone"), item(2, "photos://locked"), item(3, "photos://ok")]
        var (_, outcome, left) = try await run(all, pick: [1, 2, 3], photos: MockPhotos(["ok"], locked: ["locked"]))
        XCTAssertEqual(outcome.removedCount, 2)
        XCTAssertEqual(outcome.alreadyGoneCount, 1)
        XCTAssertEqual(left, [2])
        // With limited access an unseen item may still exist.
        (_, outcome, left) = try await run(all, pick: [1, 3], photos: MockPhotos(["ok"], access: .limited))
        XCTAssertEqual(outcome.kept.map(\.id), [1])
        XCTAssertEqual(left, [1, 2])
    }

    func testOldPicturePostsLoseOnlyTheirRecord() async throws {
        let photos = MockPhotos(["1", "2"])
        let (plan, outcome, left) = try await run([item(1, "photos://1", count: 4), item(2, "photos://2", count: 1)],
                                                  pick: [1, 2], photos: photos)
        XCTAssertFalse(plan.hasOriginals)
        XCTAssertEqual(plan.incompleteCount, 2)
        XCTAssertEqual(outcome.removedCount, 2)
        XCTAssertTrue(left.isEmpty)
        let batches = await photos.batches
        XCTAssertTrue(batches.isEmpty)
    }

    func testRefusesFilesThatAreNotThisDownload() async throws {
        let outside = root.appendingPathComponent("outside.mp4")
        try Data("x".utf8).write(to: outside)
        let reused = try file("reused.mp4")   // saved long after record 2
        let folder = paths.documentsCategoryDir(.video)
        let link = folder.appendingPathComponent("link.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let items = [item(1, outside.absoluteString), item(2, reused.absoluteString, saved: Date(timeIntervalSinceNow: -3600)),
                     item(3, folder.absoluteString), item(4, link.absoluteString), item(5, "content://media/1"),
                     item(6, folder.appendingPathComponent("gone.mp4").absoluteString)]
        let (_, outcome, left) = try await run(items, pick: [1, 2, 3, 4, 5, 6], photos: MockPhotos([]))
        XCTAssertEqual(left, [1, 2, 3, 4, 5])
        XCTAssertEqual(outcome.alreadyGoneCount, 1)
        XCTAssertTrue(exists(outside)); XCTAssertTrue(exists(reused)); XCTAssertTrue(exists(folder))
    }

    func testFindsTheFileAfterTheContainerMoved() async throws {
        let url = try file("a.mp4")
        let old = "file:///old/Documents/" + url.path.components(separatedBy: "/Documents/")[1]
        let encoded = old.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.union(CharacterSet(charactersIn: ":")))!
        let (_, outcome, _) = try await run([item(1, encoded)], pick: [1], photos: MockPhotos([]))
        XCTAssertEqual(outcome.removedCount, 1)
        XCTAssertFalse(exists(url))
    }
}

private actor MockPhotos: PhotoDeleting {
    private var visible: Set<String>
    private let locked: Set<String>
    private let access: PhotoDeleteAccess
    private let failure: (any Error)?
    private(set) var batches: [[String]] = []
    private(set) var askedForAccess = false

    init(_ visible: Set<String>, locked: Set<String> = [], access: PhotoDeleteAccess = .full, failure: (any Error)? = nil) {
        self.visible = visible
        self.locked = locked
        self.access = access
        self.failure = failure
    }

    func requestAccess() async -> PhotoDeleteAccess {
        askedForAccess = true
        return access
    }

    func lookup(_ ids: [String]) async -> [String: Bool] {
        var found: [String: Bool] = [:]
        for id in ids where visible.contains(id) || locked.contains(id) { found[id] = !locked.contains(id) }
        return found
    }

    func delete(_ ids: [String]) async throws {
        if let failure { throw failure }
        batches.append(ids)
        visible.subtract(ids)
    }
}
