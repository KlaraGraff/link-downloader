import Foundation

/// `UserDefaults`-backed persistence for lightweight `AppPreferences` (PLAN.md §15.3).
public final class UserDefaultsPreferencesStore: PreferencesStore, @unchecked Sendable {
    public static let defaultKey = "io.github.klaragraff.linkdownloader.preferences.v1"

    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    public init(userDefaults: UserDefaults = .standard, key: String = UserDefaultsPreferencesStore.defaultKey) {
        self.defaults = userDefaults
        self.key = key
    }

    public convenience init?(suiteName: String, key: String = UserDefaultsPreferencesStore.defaultKey) {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return nil }
        self.init(userDefaults: defaults, key: key)
    }

    public func load() async -> AppPreferences {
        let data = lock.withLock { defaults.data(forKey: key) }
        guard let data, let decoded = try? JSONDecoder().decode(AppPreferences.self, from: data) else {
            return AppPreferences()
        }
        return decoded
    }

    public func save(_ preferences: AppPreferences) async {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        lock.withLock {
            defaults.set(data, forKey: key)
        }
    }
}
