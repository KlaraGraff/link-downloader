import XCTest
@testable import CoreKit

final class NativeMediaSaverTests: XCTestCase {
    func testUncommittedPlaceholderIsFetchedBeforeCreatingReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let directory = NativeMediaSaver.receiptDirectory(paths: paths, taskID: "A")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("input.mp4")
        try Data([1]).write(to: source)
        try Data("pending:never-committed".utf8).write(to: directory.appendingPathComponent("primary"))
        let backend = MockPhotoLibraryBackend()
        let result = try await NativeMediaSaver.$saveTaskID.withValue("A") {
            try await NativeMediaSaver(paths: paths, photoLibrary: backend, playabilityChecker: { _ in true })
                .saveVideo(fileURL: source, suggestedFilename: "out.mp4", destination: .photos)
        }
        let checked = await backend.verifiedIDs
        XCTAssertEqual(checked, ["never-committed"])
        XCTAssertEqual(result.primaryURI, "photos://mock-video-1")
    }

    func testDefinitePhotoFailureAllowsRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("clip.mp4")
        try Data([1]).write(to: video)
        let backend = MockPhotoLibraryBackend()
        await backend.failNextCreation()
        let saver = NativeMediaSaver(paths: .temporary(root: root), photoLibrary: backend, playabilityChecker: { _ in true })
        do {
            _ = try await saver.saveVideo(fileURL: video, suggestedFilename: "out.mp4", destination: .photos)
            XCTFail("Expected definite failure")
        } catch MediaSaverError.photoAssetCreationFailed {}
        let result = try await saver.saveVideo(fileURL: video, suggestedFilename: "out.mp4", destination: .photos)
        XCTAssertEqual(result.primaryURI, "photos://mock-video-1")
    }

    func testMissingIdentifierKeepsIntentForVideoAndLivePhoto() async throws {
        for live in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = StoragePaths.temporary(root: root)
            let video = root.appendingPathComponent("clip.mp4")
            let photo = root.appendingPathComponent("photo.jpg")
            try Data([1]).write(to: video)
            try Data([2]).write(to: photo)
            let backend = MockPhotoLibraryBackend()
            await backend.omitIdentifier()
            let saver = NativeMediaSaver(paths: paths, photoLibrary: backend, playabilityChecker: { _ in true },
                                         livePhotoSaver: { pair in
                try await backend.saveVideo(at: pair.videoURL, originalFilename: nil)
            })
            for _ in 0..<2 {
                do {
                    _ = try await NativeMediaSaver.$saveTaskID.withValue("A") {
                        if live {
                            return try await saver.saveGallery(files: [], livePhotoPairs: [
                                LivePhotoPairPath(photoURL: photo, videoURL: video)
                            ], albumTitle: nil)
                        }
                        return try await saver.saveVideo(fileURL: video, suggestedFilename: "clip.mp4", destination: .photos)
                    }
                    XCTFail("Missing identifier cannot prove success")
                } catch MediaSaverError.photoCommitUncertain {}
            }
            let count = await backend.originalFilenames.count
            XCTAssertEqual(count, 1)
            let intent = NativeMediaSaver.receiptDirectory(paths: paths, taskID: "A")
                .appendingPathComponent(live ? "live-0" : "primary")
            XCTAssertEqual(try Data(contentsOf: intent), Data())
        }
    }

    func testReceiptWriteFailureRetriesPersistenceWithoutRecreatingAssets() async throws {
        for destination: SaveDestination? in [.photos, .both, nil] {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let paths = StoragePaths.temporary(root: root)
            let work = paths.workDirectory(forTaskID: "retry")
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }
            let first = work.appendingPathComponent(destination == nil ? "a.jpg" : "a.mp4")
            let second = work.appendingPathComponent("b.jpg")
            try Data([1]).write(to: first)
            try Data([2]).write(to: second)
            let backend = MockPhotoLibraryBackend()
            let directory = NativeMediaSaver.receiptDirectory(paths: paths, taskID: work.lastPathComponent)
            await backend.blockReceiptWrite(in: directory)
            func save() async throws -> SavedMediaResult {
                try await NativeMediaSaver.$saveTaskID.withValue(work.lastPathComponent) {
                    let saver = NativeMediaSaver(paths: paths, photoLibrary: backend, playabilityChecker: { _ in true })
                    if let destination {
                        return try await saver.saveVideo(fileURL: first, suggestedFilename: "out.mp4", destination: destination)
                    }
                    return try await saver.saveGallery(files: [first, second], livePhotoPairs: [], albumTitle: nil)
                }
            }
            do {
                _ = try await save()
                XCTFail("Receipt persistence should fail")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileWriteNoPermission)
            }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            let result = try await save()
            XCTAssertEqual(result.primaryURI, destination == nil ? "photos://mock-image-1" : "photos://mock-video-1")
            let count = await backend.originalFilenames.count
            XCTAssertEqual(count, destination == nil ? 2 : 1)
        }
    }

    func testUnresolvedPhotoCommitDoesNotReplayAfterRestart() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let directory = NativeMediaSaver.receiptDirectory(paths: paths, taskID: "interrupted")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("input.mp4")
        try Data([1]).write(to: source)
        let intent = directory.appendingPathComponent("primary")
        try Data().write(to: intent)
        let backend = MockPhotoLibraryBackend()
        do {
            _ = try await NativeMediaSaver.$saveTaskID.withValue("interrupted") {
                try await NativeMediaSaver(paths: paths, photoLibrary: backend, playabilityChecker: { _ in true })
                    .saveVideo(fileURL: source, suggestedFilename: "out.mp4", destination: .photos)
            }
            XCTFail("An unresolved intent is not a confirmed commit")
        } catch MediaSaverError.photoCommitUncertain {}
        XCTAssertEqual(try Data(contentsOf: intent), Data())
        let commits = await backend.originalFilenames.count
        XCTAssertEqual(commits, 0)
    }

    #if os(macOS)
    func testQualityFallbackAfterPublishFailureKeepsPhotoReceipt() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = StoragePaths.temporary(root: root)
        let work = paths.workDirectory(forTaskID: "fallback")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let backend = MockPhotoLibraryBackend()
        await backend.interruptPublish(in: paths.documentsCategoryDir(.video))
        func save() async throws -> SavedMediaResult {
            // Exercise the shared bridge's real candidate loop and cleanup with offline transfers.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            let repo = (0..<7).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
            process.arguments = ["python3", "-IB", "-c", """
                import json, pathlib, sys
                from types import SimpleNamespace as NS
                sys.path.insert(0, sys.argv[1])
                work = pathlib.Path(sys.argv[2])
                opts = [NS(tag=f'{n}p', res=n, kind='video', preview=False, streams=[n], convert='') for n in (1080, 720)]
                sys.modules['parse_results'] = NS(selection=lambda *_: ({'title':'test'}, opts, 0), _choice=lambda _: '')
                sys.modules['app'] = NS(fastdl=NS(ChangedPart=KeyError, ChangedStream=ValueError, Starved=TimeoutError),
                                        song_tags=NS(of=lambda _: None))
                def transfer(info, opt, *args, **kwargs):
                    if opt.res == 1080:
                        raise RuntimeError('unavailable')
                    video = work / 'video.mp4'
                    assert not video.exists()
                    video.write_bytes(b'video')
                    return [str(video)], []
                frag = NS(next_round=lambda: None, can_skip=lambda: False, offline=False, dead=True, note=lambda _: '')
                sys.modules['android_bridge'] = NS(_core=NS(fragfix=NS(FragState=lambda: frag)), _download_option=transfer,
                                                   _cover_url=lambda _: None)
                import bridge_download as bridge
                bridge._answers = lambda *_: True
                result = json.loads(bridge.download('test', 0, str(work), NS(is_cancelled=lambda: False), False))
                assert (result['fallback'], result['tag']) == ('1080p', '720p'), result
                """, repo.appendingPathComponent("android/app/src/main/python").path, work.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return try await NativeMediaSaver.$saveTaskID.withValue(work.lastPathComponent) {
                try await NativeMediaSaver(paths: paths, photoLibrary: backend, playabilityChecker: { _ in true })
                    .saveVideo(fileURL: work.appendingPathComponent("video.mp4"), suggestedFilename: "out.mp4", destination: .both)
            }
        }
        do {
            _ = try await save()
            XCTFail("Publish should fail")
        } catch {}
        let result = try await save()
        XCTAssertEqual(result.primaryURI, "photos://mock-video-1")
        let commits = await backend.originalFilenames.count
        XCTAssertEqual(commits, 1)
    }
    #endif

    func testBothRetryAfterFilesFailureCommitsPhotosOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let source = root.appendingPathComponent("input.mp4")
        try Data([1]).write(to: source)
        try Data([2]).write(to: paths.documents)
        let backend = MockPhotoLibraryBackend()
        func save() async throws -> SavedMediaResult {
            try await NativeMediaSaver(paths: paths, photoLibrary: backend, playabilityChecker: { _ in true })
                .saveVideo(fileURL: source, suggestedFilename: "out.mp4", destination: .both)
        }
        do {
            _ = try await save()
            XCTFail("Documents is blocked")
        } catch {}
        try FileManager.default.removeItem(at: paths.documents)
        let result = try await save()
        XCTAssertEqual(result.primaryURI, "photos://mock-video-1")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(result.secondaryFileURL)), Data([1]))
        let commits = await backend.originalFilenames.count
        XCTAssertEqual(commits, 1)
    }

    func testBothRetryAfterPublishFailureVerifiesExistingAsset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        let source = root.appendingPathComponent("input.mp4")
        try Data([1]).write(to: source)
        let backend = MockPhotoLibraryBackend()
        await backend.interruptPublish(in: paths.documentsCategoryDir(.video))
        func save() async throws -> SavedMediaResult {
            try await NativeMediaSaver.$saveTaskID.withValue("publish") {
                try await NativeMediaSaver(paths: paths, photoLibrary: backend, playabilityChecker: { _ in true })
                    .saveVideo(fileURL: source, suggestedFilename: "out.mp4", destination: .both)
            }
        }
        do {
            _ = try await save()
            XCTFail("Publish should fail after the staged file disappears")
        } catch {}
        let result = try await save()
        XCTAssertEqual(result.primaryURI, "photos://mock-video-1")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(result.secondaryFileURL)), Data([1]))
        let verified = await backend.verifiedIDs
        XCTAssertEqual(verified, ["mock-video-1"])
        let commits = await backend.originalFilenames.count
        XCTAssertEqual(commits, 1)
    }

    func testGalleryRetryReusesCommittedItemsAcrossSaverInstances() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.jpg")
        let second = root.appendingPathComponent("second.jpg")
        try Data([1]).write(to: first)
        let backend = MockPhotoLibraryBackend()
        func save() async throws -> SavedMediaResult {
            try await NativeMediaSaver(paths: .temporary(root: root), photoLibrary: backend)
                .saveGallery(files: [first, second], livePhotoPairs: [], albumTitle: nil)
        }
        do {
            _ = try await save()
            XCTFail("Second image is missing")
        } catch MediaSaverError.sourceFileMissing {}
        try Data([2]).write(to: second)
        let result = try await save()
        XCTAssertEqual(result.primaryURI, "photos://mock-image-1")
        let commits = await backend.originalFilenames.count
        XCTAssertEqual(commits, 2)
    }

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

    func testTitleToFilenameSanitizesAndCapsBytes() {
        let saver = NativeMediaSaver(photoLibrary: MockPhotoLibraryBackend())
        func name(_ raw: String) -> String { saver.sanitizedFilenameWithExtension(raw, defaultExtension: "mp4") }

        // Unsafe characters, control chars, leading dots, trailing spaces/dots.
        let unsafe = name("..a/b\\c:d*e?f\"g<h>i|j\u{0}\u{7}k .. .mp4")
        XCTAssertEqual(unsafe, "a b c：d e？f g h i｜j k.mp4")
        XCTAssertFalse(unsafe.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })

        // Long CJK title: capped by UTF-8 bytes, cut on a character boundary, extension kept.
        let cjk = name(String(repeating: "测试标题", count: 30) + " [1080P].mp4")
        XCTAssertLessThanOrEqual(cjk.utf8.count, NativeMediaSaver.maxFilenameBytes)
        XCTAssertTrue(cjk.hasSuffix("测.mp4") || cjk.hasSuffix("试.mp4") || cjk.hasSuffix("标.mp4") || cjk.hasSuffix("题.mp4"))
        XCTAssertNotNil(cjk.data(using: .utf8))

        // Emoji (multi-scalar graphemes) never split.
        let family = "👨‍👩‍👧‍👦"
        let emoji = name(String(repeating: family, count: 20) + ".mp4")
        XCTAssertLessThanOrEqual(emoji.utf8.count, NativeMediaSaver.maxFilenameBytes)
        XCTAssertTrue(emoji.dropLast(4).allSatisfy { String($0) == family })
        XCTAssertTrue(emoji.hasSuffix(".mp4"))
        XCTAssertEqual(name("a\u{202E}4pm.exe [720P].mp4"), "a 4pm.exe [720P].mp4", "bidi override must not survive")

        // Title with dots keeps them; only the real extension is split off.
        XCTAssertEqual(name("Vol.2 第1集 [720P].MP4"), "Vol.2 第1集 [720P].mp4")
        XCTAssertEqual(name("???"), "？？？.mp4")
        XCTAssertEqual(name("  ...  .mp4"), "video.mp4")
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
        let photoNames = await photoMock.originalFilenames
        XCTAssertEqual(photoNames, ["我的视频 [1080P].mp4"], "Photos asset must be named after the title, not input.mp4")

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

        // 3. Duplicate filename in Files -> appends ` (2)` without overwriting.
        let duplicateResult = try await unplayableSaver.saveVideo(
            fileURL: sourceURL,
            suggestedFilename: "AV1视频 [4K].mp4",
            destination: .files
        )
        let duplicateURL = try XCTUnwrap(URL(string: duplicateResult.primaryURI))
        XCTAssertNotEqual(duplicateURL, savedFallbackURL)
        XCTAssertEqual(duplicateURL.lastPathComponent, "AV1视频 [4K] (2).mp4")
        let third = try await unplayableSaver.saveVideo(fileURL: sourceURL, suggestedFilename: "AV1视频 [4K].mp4", destination: .files)
        XCTAssertEqual(try XCTUnwrap(URL(string: third.primaryURI)).lastPathComponent, "AV1视频 [4K] (3).mp4")

        // 4. `.both` writes to Photos AND Files.
        let bothResult = try await playableSaver.saveVideo(
            fileURL: sourceURL,
            suggestedFilename: "双存视频.mp4",
            destination: .both
        )
        XCTAssertTrue(bothResult.primaryURI.hasPrefix("photos://"))
        XCTAssertNotNil(bothResult.secondaryFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bothResult.secondaryFileURL!.path))
        XCTAssertEqual(bothResult.outputs?.map(\.role), [.main, .copy])
        XCTAssertEqual(bothResult.outputs?.map(\.uri), [bothResult.primaryURI, bothResult.secondaryFileURL!.absoluteString])
        XCTAssertEqual(bothResult.outputs?.first?.identity, "")
        XCTAssertEqual(bothResult.outputs?.last?.identity.isEmpty, false)
    }

    /// iOS can move the container on an update. History keeps the old absolute URI.
    func testSavedFileIsFoundAfterContainerMoves() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("old", isDirectory: true)
        let new = root.appendingPathComponent("new", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source.m4a")
        try Data("audio".utf8).write(to: source)
        let saved = try await NativeMediaSaver(paths: .temporary(root: old), photoLibrary: StubPhotoBackend())
            .saveVideo(fileURL: source, suggestedFilename: "歌曲 #1 100%.m4a", destination: .files)
        try FileManager.default.moveItem(at: old, to: new)

        let paths = StoragePaths.temporary(root: new)
        let saver = NativeMediaSaver(paths: paths, photoLibrary: StubPhotoBackend())
        let path = try XCTUnwrap(URL(string: saved.primaryURI)).path
        for uri in [saved.primaryURI, path] {
            guard case .localFile(let found) = await saver.resolveAsset(savedURI: uri) else {
                XCTFail("Not found: \(uri)")
                continue
            }
            XCTAssertTrue(found.path.hasPrefix(paths.documentsVisibleRoot.path + "/"))
            XCTAssertEqual(try Data(contentsOf: found), Data("audio".utf8))
        }
        // Deleted files, and paths that try to leave the folder, are still missing.
        for name in ["视频/deleted.m4a", "../../../source.m4a"] {
            let gone = await saver.resolveAsset(savedURI: "\(old.path)/Documents/链接解析下载器/\(name)")
            XCTAssertEqual(gone, .missing)
        }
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
        // Every picture is listed, not only the first.
        XCTAssertEqual(galleryRes.outputs?.map(\.uri), [galleryRes.primaryURI, "photos://live-asset-1"])
        XCTAssertEqual(galleryRes.outputs?.map(\.number), [1, 2])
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
    private var failCreation = false
    func failNextCreation() { failCreation = true }
    private var missingID = false
    func omitIdentifier() { missingID = true }
    private var blockedDirectory: URL?

    func blockReceiptWrite(in directory: URL) { blockedDirectory = directory }

    private func afterCommit() throws {
        if missingID {
            _ = try SystemPhotoLibraryBackend.creationResult(success: true, identifier: nil, error: nil).get()
        }
        guard let directory = blockedDirectory else { return }
        blockedDirectory = nil
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
    }

    private var interruptDirectory: URL?
    private(set) var verifiedIDs: [String] = []

    func interruptPublish(in directory: URL) {
        interruptDirectory = directory
    }

    private(set) var originalFilenames: [String?] = []

    func saveVideo(at fileURL: URL, originalFilename: String?) async throws -> String {
        if failCreation {
            failCreation = false
            return try SystemPhotoLibraryBackend.creationResult(
                success: false, identifier: nil, error: CocoaError(.fileWriteOutOfSpace)
            ).get()
        }
        originalFilenames.append(originalFilename)
        counter += 1
        if let directory = interruptDirectory {
            interruptDirectory = nil
            let staged = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix(".staging-") }
            try FileManager.default.removeItem(at: XCTUnwrap(staged))
        }
        let id = "mock-video-\(counter)"
        savedIDs.insert(id)
        try afterCommit()
        return id
    }

    func saveImage(at fileURL: URL, originalFilename: String?) async throws -> String {
        originalFilenames.append(originalFilename)
        counter += 1
        let id = "mock-image-\(counter)"
        savedIDs.insert(id)
        try afterCommit()
        return id
    }

    func assetExists(localIdentifier: String) async -> Bool {
        verifiedIDs.append(localIdentifier)
        return savedIDs.contains(localIdentifier)
    }
}
