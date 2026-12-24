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

    /// Two players, never paused: only the one in its small window writes while it plays.
    @MainActor
    func testPositionIsSavedWhilePlayingInTheSmallWindow() async throws {
        let root = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "resume-window")
        let (name, defaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "resume-window")
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let store = PlaybackPositions(defaults: defaults)
        // Written first: encoding must not run while a player's clock does.
        let urls = (0..<2).map { root.appendingPathComponent("silent\($0).mp4") }
        for url in urls { try await MP4MergerWiringTests.writeSyntheticH264Video(to: url, durationSeconds: 40) }
        var players: [AVPlayer] = []
        var keys: [String] = []
        let resumes = [true, false].map { _ in PlaybackResume(defaults: defaults) }
        for (index, inWindow) in [true, false].enumerated() {
            let url = urls[index]
            let target = MediaPlayerTarget(title: "Silent", source: .localFile(url))
            store.save(14, duration: 40, for: target.positionKey) // plays from 12, next save at 15
            let player = AVPlayer(url: url)
            resumes[index].start(player, target: target) { inWindow }
            players.append(player)
            keys.append(target.positionKey)
        }
        defer { for (resume, player) in zip(resumes, players) { resume.stop(player) } }
        for _ in 0..<750 where players.contains(where: { $0.currentTime().seconds < 16 }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(players.allSatisfy { $0.timeControlStatus == .playing && $0.currentTime().seconds >= 16 })
        XCTAssertEqual(try XCTUnwrap(store.position(for: keys[0])), 15, accuracy: 0.5)
        XCTAssertEqual(store.position(for: keys[1]), 14)
    }

    @MainActor
    func testLateSaveFromTheOldVideoLeavesTheNewOneAlone() async throws {
        let root = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "resume-switch")
        let (name, defaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "resume-switch")
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let store = PlaybackPositions(defaults: defaults)
        let resume = PlaybackResume(defaults: defaults)
        // Written first: encoding must not run while a player's clock does.
        let urls = (0..<2).map { root.appendingPathComponent("silent\($0).mp4") }
        for url in urls { try await MP4MergerWiringTests.writeSyntheticH264Video(to: url, durationSeconds: 40) }
        var opened: [(player: AVPlayer, key: String)] = []
        for (index, position) in [10.0, 30.0].enumerated() {
            let url = urls[index]
            let target = MediaPlayerTarget(title: "Silent", source: .localFile(url))
            store.save(position, duration: 40, for: target.positionKey)
            let player = AVPlayer(url: url)
            opened.append((player, target.positionKey))
            resume.start(player, target: target) { true }
            for _ in 0..<250 where player.timeControlStatus != .playing {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(player.timeControlStatus, .playing)
        }
        let (old, new) = (opened[0], opened[1])
        defer { resume.stop(new.player) }
        XCTAssertEqual(old.player.timeControlStatus, .paused)
        XCTAssertEqual(try XCTUnwrap(store.position(for: old.key)), 8, accuracy: 1)
        let saved = store.position(for: new.key)
        resume.sceneChanged(.background, player: old.player)
        XCTAssertEqual(store.position(for: new.key), saved)
        resume.sceneChanged(.background, player: new.player)
        XCTAssertEqual(try XCTUnwrap(store.position(for: new.key)), 28, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(store.position(for: old.key)), 8, accuracy: 1)
    }

    /// Runs on the main thread every few seconds in the small window; the log shows the time it takes.
    func testSavingIntoAFullListIsMeasured() throws {
        let (name, defaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "resume-speed")
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PlaybackPositions(defaults: defaults)
        defaults.set(Dictionary(uniqueKeysWithValues: (0..<500).map {
            ("photos://\(UUID().uuidString)/L0/001", ["seconds": 10.0, "duration": 100.0, "updatedAt": Double($0)])
        }), forKey: "player.positions")
        measure { store.save(20, duration: 100, for: "current") }
        XCTAssertEqual(store.position(for: "current"), 20)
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
