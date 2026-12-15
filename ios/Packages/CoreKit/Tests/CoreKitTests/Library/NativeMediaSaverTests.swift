import XCTest
@testable import CoreKit

final class NativeMediaSaverTests: XCTestCase {
    func testSafeFilenameSanitizesForbiddenCharactersAndPreservesEmoji() {
        let saver = NativeMediaSaver(photoLibrary: MockPhotoLibraryBackend())

        let cleaned = saver.safeFilename("  A/B\\C:D?E*F\"G<H>I|J\nK\tL...  ", maxLength: 80)
        XCTAssertFalse(cleaned.contains("/"))
        XCTAssertFalse(cleaned.contains("\\"))
        XCTAssertFalse(cleaned.contains(":"))
        XCTAssertFalse(cleaned.contains("?"))
        XCTAssertFalse(cleaned.contains("*"))
        XCTAssertFalse(cleaned.contains("\""))
        XCTAssertFalse(cleaned.contains("<"))
        XCTAssertFalse(cleaned.contains(">"))
        XCTAssertFalse(cleaned.contains("|"))
        XCTAssertFalse(cleaned.contains("\n"))
        XCTAssertFalse(cleaned.contains("\t"))
        XCTAssertTrue(cleaned.contains("："))
        XCTAssertTrue(cleaned.contains("？"))
        XCTAssertTrue(cleaned.contains("｜"))
        XCTAssertFalse(cleaned.hasSuffix("."))

        // Emoji truncation respects grapheme clusters.
        let emojiName = saver.safeFilename("🎬🎥🎞️测试标题", maxLength: 4)
        XCTAssertEqual(emojiName, "🎬🎥🎞️测")

        // Blank / symbol-only fallback.
        XCTAssertEqual(saver.safeFilename("   ...///   ", maxLength: 80), "video")
    }

    func testSaveVideoPlayableAndUnplayableFallbackAndDeduplication() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Saver-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        let sourceURL = tempRoot.appendingPathComponent("input.mp4", isDirectory: false)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try Data("fake-mp4-data".utf8).write(to: sourceURL)

        let photoMock = MockPhotoLibraryBackend()

        // 1. Playable video -> Photos.
        let playableSaver = NativeMediaSaver(
            paths: paths,
            photoLibrary: photoMock,
            playabilityChecker: { _ in true }
        )
        let photoResult = try await playableSaver.saveVideo(
            fileURL: sourceURL,
            suggestedFilename: "我的视频 [1080P].mp4",
            destination: .photos
        )
        XCTAssertTrue(photoResult.primaryURI.hasPrefix("photos://"))
        XCTAssertEqual(photoResult.fileSizeBytes, 13)

        // 2. Unplayable video (e.g. AV1 on older device) -> automatically degrades to Files.
        let unplayableSaver = NativeMediaSaver(
            paths: paths,
            photoLibrary: photoMock,
            playabilityChecker: { _ in false }
        )
        let fallbackResult = try await unplayableSaver.saveVideo(
            fileURL: sourceURL,
            suggestedFilename: "AV1视频 [4K].mp4",
            destination: .photos
        )
        XCTAssertTrue(fallbackResult.primaryURI.hasPrefix("file://"))
        let savedFallbackURL = try XCTUnwrap(URL(string: fallbackResult.primaryURI))
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedFallbackURL.path))
        XCTAssertTrue(savedFallbackURL.path.contains("链接解析下载器/视频/"))

        // 3. Duplicate filename in Files -> appends ` (1)` without overwriting.
        let duplicateResult = try await unplayableSaver.saveVideo(
            fileURL: sourceURL,
            suggestedFilename: "AV1视频 [4K].mp4",
            destination: .files
        )
        let duplicateURL = try XCTUnwrap(URL(string: duplicateResult.primaryURI))
        XCTAssertNotEqual(duplicateURL, savedFallbackURL)
        XCTAssertTrue(duplicateURL.lastPathComponent.contains("(1)"))

        // 4. `.both` writes to Photos AND Files.
        let bothResult = try await playableSaver.saveVideo(
            fileURL: sourceURL,
            suggestedFilename: "双存视频.mp4",
            destination: .both
        )
        XCTAssertTrue(bothResult.primaryURI.hasPrefix("photos://"))
        XCTAssertNotNil(bothResult.secondaryFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bothResult.secondaryFileURL!.path))
    }

    func testSaveGallerySaveExtraAndResolveAsset() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-Saver-Extra-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths(
            applicationSupport: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            documents: tempRoot.appendingPathComponent("Documents", isDirectory: true),
            caches: tempRoot.appendingPathComponent("Caches", isDirectory: true)
        )
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let imgURL = tempRoot.appendingPathComponent("p1.jpg")
        let livePhotoURL = tempRoot.appendingPathComponent("lp.jpg")
        let liveVideoURL = tempRoot.appendingPathComponent("lp.mov")
        let srtURL = tempRoot.appendingPathComponent("sub.srt")
        try Data("jpg1".utf8).write(to: imgURL)
        try Data("lpjpg".utf8).write(to: livePhotoURL)
        try Data("lpmov".utf8).write(to: liveVideoURL)
        try Data("subtitle".utf8).write(to: srtURL)

        let photoMock = MockPhotoLibraryBackend()
        let liveCalled = ActorBox<Int>(0)
        let saver = NativeMediaSaver(
            paths: paths,
            photoLibrary: photoMock,
            playabilityChecker: { _ in true },
            livePhotoSaver: { pair in
                await liveCalled.mutate { $0 += 1 }
                XCTAssertEqual(pair.photoURL, livePhotoURL)
                return "photos://live-asset-1"
            }
        )

        let galleryRes = try await saver.saveGallery(
            files: [imgURL],
            livePhotoPairs: [LivePhotoPairPath(photoURL: livePhotoURL, videoURL: liveVideoURL)],
            albumTitle: "抖音实况图集"
        )
        XCTAssertTrue(galleryRes.primaryURI.hasPrefix("photos://"))
        XCTAssertEqual(galleryRes.fileSizeBytes, 14)
        let liveCount = await liveCalled.value
        XCTAssertEqual(liveCount, 1)

        // Extra subtitle saved into `Documents/链接解析下载器/字幕/`.
        let savedSub = try await saver.saveExtra(fileURL: srtURL, category: .subtitles, filename: "标题:测试.zh.srt")
        XCTAssertTrue(savedSub.path.contains("链接解析下载器/字幕/"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedSub.path))

        // Asset resolution checks.
        let resolvedLocal = await saver.resolveAsset(savedURI: savedSub.absoluteString)
        XCTAssertEqual(resolvedLocal, .localFile(savedSub))

        let resolvedMissing = await saver.resolveAsset(savedURI: "file:///nonexistent/missing.mp4")
        XCTAssertEqual(resolvedMissing, .missing)

        let resolvedPhoto = await saver.resolveAsset(savedURI: galleryRes.primaryURI)
        if case .photoLibrary(let id) = resolvedPhoto {
            XCTAssertFalse(id.isEmpty)
        } else {
            XCTFail("Expected .photoLibrary resolution")
        }
    }
}

private actor MockPhotoLibraryBackend: PhotoLibraryBackend {
    private var savedIDs: Set<String> = []
    private var counter = 0

    func saveVideo(at fileURL: URL) async throws -> String {
        counter += 1
        let id = "mock-video-\(counter)"
        savedIDs.insert(id)
        return id
    }

    func saveImage(at fileURL: URL) async throws -> String {
        counter += 1
        let id = "mock-image-\(counter)"
        savedIDs.insert(id)
        return id
    }

    func assetExists(localIdentifier: String) async -> Bool {
        savedIDs.contains(localIdentifier)
    }
}
