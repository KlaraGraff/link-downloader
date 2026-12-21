import Foundation
import MediaKit

protocol PreferenceStore {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: PreferenceStore {}

struct Preferences {
    let store: PreferenceStore
    private let key = "player.danmaku"

    func load() -> DanmakuOptions {
        guard let data = store.object(forKey: key) as? Data,
              let options = try? JSONDecoder().decode(DanmakuOptions.self, from: data),
              [1, 2, 4].contains(options.stride), [25, 50, 75, 100].contains(options.area),
              (0.1...1).contains(options.opacity), (0.7...1.6).contains(options.size),
              (0...10).contains(options.blockLevel) else {
            var fallback = DanmakuOptions()
            fallback.enabled = store.object(forKey: key + ".enabled") as? Bool ?? true
            return fallback
        }
        return options
    }

    func save(_ options: DanmakuOptions) {
        if let data = try? JSONEncoder().encode(options) { store.set(data, forKey: key) }
    }

    enum Change { case none, opacity, visibility, layout }

    static func change(from old: DanmakuOptions, to next: DanmakuOptions) -> Change {
        if old.size != next.size || old.area != next.area || old.stride != next.stride ||
            old.blockLevel != next.blockLevel { return .layout }
        if old.enabled != next.enabled { return .visibility }
        return old.opacity == next.opacity ? .none : .opacity
    }
}
