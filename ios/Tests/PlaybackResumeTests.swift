import XCTest
@testable import LinkDownloader

final class PlaybackResumeTests: XCTestCase {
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
