@preconcurrency import AVFoundation
import Foundation
import os
import UniformTypeIdentifiers
import XCTest
@testable import MediaKit

final class PhotosLivePhotoWriterTests: XCTestCase {
    func testCommittedLivePhotoWithoutIdentifierIsUncertain() throws {
        for identifier: String? in [nil, ""] {
            XCTAssertThrowsError(try SystemPhotosLivePhotoCommitter.committedURI(identifier: identifier)) {
                XCTAssertTrue($0 is SystemPhotosLivePhotoCommitter.MissingIdentifier)
            }
        }
        XCTAssertEqual(try SystemPhotosLivePhotoCommitter.committedURI(identifier: "asset"), "photos://asset")
    }

    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediakit-livephoto-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDir {
            try? FileManager.default.removeItem(at: workDir)
        }
    }

    private final class SpyCommitter: LivePhotoCommitter, @unchecked Sendable {
        struct Snapshot: Sendable {
            let assetIdentifier: String
            let photoAssetID: String?
            let videoContentID: String?
            let videoHasMetadataTrack: Bool
            let videoIsPlayable: Bool
            let photoExistedAtCommit: Bool
            let videoExistedAtCommit: Bool
            let capturedPhotoURL: URL
            let capturedVideoURL: URL
        }

        private let lock = OSAllocatedUnfairLock(initialState: [Snapshot]())

        var snapshots: [Snapshot] { lock.withLock { $0 } }

        func commit(_ prepared: PreparedLivePhotoPair) async throws -> String {
            let fm = FileManager.default
            let photoExists = fm.fileExists(atPath: prepared.photoURL.path)
            let videoExists = fm.fileExists(atPath: prepared.pairedVideoURL.path)
            let photoID = PhotosLivePhotoWriter.readPhotoAssetIdentifier(from: prepared.photoURL)
            let videoID = await PhotosLivePhotoWriter.readVideoContentIdentifier(from: prepared.pairedVideoURL)

            let asset = AVURLAsset(url: prepared.pairedVideoURL)
            let tracks = (try? await asset.load(.tracks)) ?? []
            let hasMeta = tracks.contains(where: { $0.mediaType == .metadata })
            let playable = (try? await asset.load(.isPlayable)) ?? false

            let snap = Snapshot(
                assetIdentifier: prepared.assetIdentifier,
                photoAssetID: photoID,
                videoContentID: videoID,
                videoHasMetadataTrack: hasMeta,
                videoIsPlayable: playable,
                photoExistedAtCommit: photoExists,
                videoExistedAtCommit: videoExists,
                capturedPhotoURL: prepared.photoURL,
                capturedVideoURL: prepared.pairedVideoURL
            )
            lock.withLock { $0.append(snap) }
            return "photos://test-live-\(prepared.assetIdentifier)"
        }
    }

    func testSaveLivePhotoInjectsMatchingIdentifiersAndStillImageTimeMetadata() async throws {
        let photoURL = workDir.appendingPathComponent("still.jpg")
        let videoURL = workDir.appendingPathComponent("motion.mp4")

        try SyntheticMediaFactory.makeStillImage(at: photoURL, uti: .jpeg)
        try await SyntheticMediaFactory.makeMuxedMP4(at: videoURL, width: 320, height: 180, fps: 24, durationSeconds: 1.0)

        let assetID = UUID().uuidString
        let committer = SpyCommitter()
        let writer = PhotosLivePhotoWriter(committer: committer)

        let savedURI = try await writer.saveLivePhoto(
            LivePhotoPair(photoURL: photoURL, pairedVideoURL: videoURL, assetIdentifier: assetID)
        )

        XCTAssertEqual(savedURI, "photos://test-live-\(assetID)")
        XCTAssertEqual(committer.snapshots.count, 1)

        let snap = try XCTUnwrap(committer.snapshots.first)
        XCTAssertTrue(snap.photoExistedAtCommit)
        XCTAssertTrue(snap.videoExistedAtCommit)
        XCTAssertEqual(snap.photoAssetID, assetID, "JPEG MakerApple[17] must match assetIdentifier")
        XCTAssertEqual(snap.videoContentID, assetID, "QuickTime content.identifier must match assetIdentifier")
        XCTAssertTrue(snap.videoHasMetadataTrack, "Paired .mov must contain still-image-time metadata track")
        XCTAssertTrue(snap.videoIsPlayable, "Paired .mov must be playable")

        // Temporary working files should be cleaned up after commit finishes.
        XCTAssertFalse(FileManager.default.fileExists(atPath: snap.capturedPhotoURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snap.capturedVideoURL.path))
    }

    func testSaveLivePhotoConvertsPNGStillToJPEGWithIdentifier() async throws {
        let pngURL = workDir.appendingPathComponent("still.png")
        let videoURL = workDir.appendingPathComponent("motion.mp4")

        try SyntheticMediaFactory.makeStillImage(at: pngURL, uti: .png)
        try await SyntheticMediaFactory.makeVideoMP4(at: videoURL, width: 320, height: 180, fps: 24, durationSeconds: 1.0)

        // Intentionally test a >36-char identifier to verify photo and video stay normalized & paired.
        let longID = "LIVE-PNG-\(UUID().uuidString)"
        let expectedID = PhotosLivePhotoWriter.normalizedAssetIdentifier(longID)
        XCTAssertEqual(expectedID.utf8.count, 36)

        let committer = SpyCommitter()
        let writer = PhotosLivePhotoWriter(committer: committer)

        _ = try await writer.saveLivePhoto(
            LivePhotoPair(photoURL: pngURL, pairedVideoURL: videoURL, assetIdentifier: longID)
        )

        let snap = try XCTUnwrap(committer.snapshots.first)
        XCTAssertEqual(snap.capturedPhotoURL.pathExtension.lowercased(), "jpg")
        XCTAssertEqual(snap.assetIdentifier, expectedID)
        XCTAssertEqual(snap.photoAssetID, expectedID)
        XCTAssertEqual(snap.videoContentID, expectedID)
    }

    func testSaveLivePhotoRejectsEmptyIdentifierOrMissingFiles() async throws {
        let committer = SpyCommitter()
        let writer = PhotosLivePhotoWriter(committer: committer)

        do {
            _ = try await writer.saveLivePhoto(
                LivePhotoPair(
                    photoURL: workDir.appendingPathComponent("missing.jpg"),
                    pairedVideoURL: workDir.appendingPathComponent("missing.mp4"),
                    assetIdentifier: "   "
                )
            )
            XCTFail("Expected failure for empty assetIdentifier")
        } catch let error as MediaKitError {
            if case .livePhotoFailed = error {
                // Expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        do {
            _ = try await writer.saveLivePhoto(
                LivePhotoPair(
                    photoURL: workDir.appendingPathComponent("missing.jpg"),
                    pairedVideoURL: workDir.appendingPathComponent("missing.mp4"),
                    assetIdentifier: "VALID-ID"
                )
            )
            XCTFail("Expected failure for missing photo file")
        } catch let error as MediaKitError {
            if case .unreadableInput = error {
                // Expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }
}
