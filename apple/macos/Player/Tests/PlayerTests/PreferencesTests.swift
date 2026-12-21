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

    func testReopeningDenseSourceUsesClosestAffordableDensity() async throws {
        let source = OverlaySource()
        let pixels = CGSize(width: 1920, height: 1080)
        let text = String(repeating: "W", count: 220)
        let row = #"<d p="0,5,64,1">\#(text)</d>"#
        var saved = DanmakuOptions()
        saved.stride = 1
        preferences.save(saved)
        let options = preferences.load()
        for (count, expected) in [(1, 1), (12, 2), (24, 4), (100, nil)] as [(Int, Int?)] {
            let data = Data("<i>\(String(repeating: row, count: count))</i>".utf8)
            XCTAssertTrue(OverlaySource.valid(data))
            let result = await source.fittingTimeline(data, pixels: pixels, options: options)
            XCTAssertEqual(result?.1, expected, "count \(count)")
            if let expected {
                XCTAssertEqual(result?.0.layout.items.count, count / expected)
            }
        }
        XCTAssertEqual(preferences.load(), saved)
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
