import MediaKit
import XCTest
@testable import LinkPlayer

private final class MemoryStore: PreferenceStore {
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

final class PreferencesTests: XCTestCase {
    private let store = MemoryStore()
    private var preferences: Preferences { Preferences(store: store) }

    func testDefaultsLegacyToggleAndRoundTrip() {
        XCTAssertEqual(preferences.load(), DanmakuOptions())
        store.set(false, forKey: "player.danmaku.enabled")
        XCTAssertFalse(preferences.load().enabled)
        var options = DanmakuOptions()
        options.size = 1.6
        options.area = 25
        options.opacity = 0.1
        options.stride = 4
        options.blockLevel = 10
        preferences.save(options)
        XCTAssertEqual(preferences.load(), options)
        options.enabled = false
        preferences.save(options)
        XCTAssertEqual(preferences.load(), options)
    }

    func testDecodesOptionsWithoutWeightAndRejectsBrokenData() {
        store.set(Data(#"{"enabled":false,"stride":1,"opacity":1,"size":0.7,"area":100}"#.utf8),
                  forKey: "player.danmaku")
        let loaded = preferences.load()
        XCTAssertFalse(loaded.enabled)
        XCTAssertEqual(loaded.blockLevel, 0)
        XCTAssertEqual(loaded.area, 100)
        store.set(Data("bad".utf8), forKey: "player.danmaku")
        XCTAssertEqual(preferences.load(), DanmakuOptions())
        for invalidate in [
            { (o: inout DanmakuOptions) in o.size = 1.7 },
            { $0.opacity = 0 },
            { $0.stride = 0 },
            { $0.area = 45 },
            { $0.blockLevel = 11 }
        ] {
            var invalid = loaded
            invalidate(&invalid)
            preferences.save(invalid)
            XCTAssertEqual(preferences.load(), DanmakuOptions())
        }
    }

    func testMostExpensiveRequiredChangeWins() {
        let old = DanmakuOptions()
        var next = old
        next.blockLevel = 0
        XCTAssertEqual(Preferences.change(from: old, to: next), .none)
        next.opacity = 0.5
        XCTAssertEqual(Preferences.change(from: old, to: next), .opacity)
        next.enabled = false
        XCTAssertEqual(Preferences.change(from: old, to: next), .visibility)
        for edit in [
            { (o: inout DanmakuOptions) in o.size = 1.1 },
            { $0.area = 50 },
            { $0.blockLevel = 1 },
            { $0.stride = 1 }
        ] {
            var layout = next
            edit(&layout)
            XCTAssertEqual(Preferences.change(from: old, to: layout), .layout)
        }
    }
}
