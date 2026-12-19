import AVFoundation
import XCTest
@testable import LinkDownloader

final class PlaybackResumeTests: XCTestCase {
    func testSharedAssetAcrossTasksAndHistory() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PlaybackPositions(defaults: defaults)
        let sources: [MediaPlayerTarget.Source] = [.photoLibrary(localIdentifier: "sample/L0/001"),
            .localFile(URL.documentsDirectory.appendingPathComponent("视频/sample.mp4"))]
        for source in sources {
            let task = MediaPlayerTarget(title: "Task", source: source)
            let history = MediaPlayerTarget(title: "Renamed", source: source)
            for (writer, reader) in [(task, history), (history, task)] {
                store.save(45, duration: 100, for: writer.positionKey)
                XCTAssertEqual(store.position(for: reader.positionKey), 45)
                store.save(99, duration: 100, for: reader.positionKey)
                XCTAssertNil(store.position(for: writer.positionKey))
            }
        }
    }

    @MainActor
    func testPauseBackgroundAndRestartBeforeDismissal() async throws {
        let root = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "resume")
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let url = root.appendingPathComponent("silent.mp4")
        try await MP4MergerWiringTests.writeSyntheticH264Video(to: url, durationSeconds: 20)
        let target = MediaPlayerTarget(title: "Silent", source: .localFile(url))
        let store = PlaybackPositions(defaults: defaults)
        let resume = PlaybackResume(defaults: defaults)
        store.save(10, duration: 20, for: target.positionKey)
        let player = AVPlayer(url: url)
        resume.start(player, target: target)
        defer { resume.stop(player) }
        for _ in 0..<250 where player.timeControlStatus != .playing {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(player.currentTime().seconds, 8, accuracy: 0.5)
        player.pause()
        for _ in 0..<100 where store.position(for: target.positionKey) == 10 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try XCTUnwrap(store.position(for: target.positionKey)), 8, accuracy: 0.5)
        _ = await player.seek(to: CMTime(seconds: 13, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
        resume.sceneChanged(.background, player: player)
        XCTAssertEqual(try XCTUnwrap(store.position(for: target.positionKey)), 13, accuracy: 0.05)
        await resume.restart(player)
        XCTAssertEqual(player.currentTime().seconds, 0, accuracy: 0.05)
        XCTAssertNil(store.position(for: target.positionKey))
    }

    func testBoundaries() {
        for seconds in [4.99, 95.01, .nan, .infinity] {
            XCTAssertFalse(PlaybackPositions.shouldSave(seconds, duration: 100))
        }
        XCTAssertFalse(PlaybackPositions.shouldSave(10, duration: .infinity))
        XCTAssertTrue(PlaybackPositions.shouldSave(5, duration: 100))
        XCTAssertTrue(PlaybackPositions.shouldSave(95, duration: 100))
    }

    func testEvictionAndClearing() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PlaybackPositions(defaults: defaults)
        let entries = Dictionary(uniqueKeysWithValues: (0..<500).map {
            (String($0), ["seconds": 10.0, "duration": 100.0, "updatedAt": Double($0)])
        })
        defaults.set(entries, forKey: "player.positions")
        store.save(20, duration: 100, for: "0")
        store.save(50, duration: 100, for: "new")
        XCTAssertNil(store.position(for: "1"))
        XCTAssertEqual(store.position(for: "0"), 20)
        XCTAssertEqual(store.position(for: "new"), 50)
        store.save(96, duration: 100, for: "new")
        XCTAssertNil(store.position(for: "new"))
    }
}
