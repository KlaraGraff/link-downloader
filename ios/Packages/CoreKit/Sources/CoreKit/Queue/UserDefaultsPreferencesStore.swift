import Foundation

/// Abstracts key-value data storage so production uses `UserDefaults` while unit tests can inject
/// an in-memory backing without writing plist files into `~/Library/Preferences`.
public protocol PreferencesKeyValueBacking: Sendable {
    func data(forKey defaultName: String) -> Data?
    func set(_ value: Data?, forKey defaultName: String)
}

/// Production `UserDefaults` backing for `UserDefaultsPreferencesStore`.
public final class UserDefaultsPreferencesBacking: PreferencesKeyValueBacking, @unchecked Sendable {
    fileprivate let defaults: UserDefaults
    fileprivate let suiteName: String?

    public init(userDefaults: UserDefaults = .standard, suiteName: String? = nil) {
        self.defaults = userDefaults
        self.suiteName = suiteName
    }

    public func data(forKey defaultName: String) -> Data? {
        defaults.data(forKey: defaultName)
    }

    public func set(_ value: Data?, forKey defaultName: String) {
        defaults.set(value, forKey: defaultName)
    }
}

/// Thread-safe in-memory key-value backing for isolated unit tests (writes nothing to disk).
public final class InMemoryPreferencesBacking: PreferencesKeyValueBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func data(forKey defaultName: String) -> Data? {
        lock.withLock { storage[defaultName] }
    }

    public func set(_ value: Data?, forKey defaultName: String) {
        lock.withLock { storage[defaultName] = value }
    }
}

/// `UserDefaults`-backed persistence for lightweight `AppPreferences` (PLAN.md §15.3).
public final class UserDefaultsPreferencesStore: PreferencesStore, @unchecked Sendable {
    public static let defaultKey = "io.github.klaragraff.linkdownloader.preferences.v1"

    private let backing: any PreferencesKeyValueBacking
    private let key: String
    private let lock = NSLock()

    public init(backing: any PreferencesKeyValueBacking, key: String = UserDefaultsPreferencesStore.defaultKey) {
        self.backing = backing
        self.key = key
    }

    public convenience init(userDefaults: UserDefaults = .standard, key: String = UserDefaultsPreferencesStore.defaultKey) {
        self.init(backing: UserDefaultsPreferencesBacking(userDefaults: userDefaults), key: key)
    }

    public convenience init?(suiteName: String, key: String = UserDefaultsPreferencesStore.defaultKey) {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return nil }
        self.init(backing: UserDefaultsPreferencesBacking(userDefaults: defaults, suiteName: suiteName), key: key)
    }

    public static func inMemory(key: String = UserDefaultsPreferencesStore.defaultKey) -> UserDefaultsPreferencesStore {
        UserDefaultsPreferencesStore(backing: InMemoryPreferencesBacking(), key: key)
    }

    public var usesInMemoryBacking: Bool {
        backing is InMemoryPreferencesBacking
    }

    public var usesStandardUserDefaults: Bool {
        guard let udBacking = backing as? UserDefaultsPreferencesBacking else { return false }
        return udBacking.defaults === UserDefaults.standard
    }

    public var suiteName: String? {
        (backing as? UserDefaultsPreferencesBacking)?.suiteName
    }

    private var didClearProxy = false

    public func consumeProxyResetNotice() -> Bool {
        lock.withLock {
            defer { didClearProxy = false }
            return didClearProxy
        }
    }

    public func load() async -> AppPreferences {
        // Serialize the read and migration so a concurrent save cannot be overwritten.
        lock.withLock {
            guard let data = backing.data(forKey: key),
                  var preferences = try? JSONDecoder().decode(AppPreferences.self, from: data) else {
                return AppPreferences()
            }
            if Self.clearProxyCredentials(in: &preferences) {
                backing.set(try? JSONEncoder().encode(preferences), forKey: key)
                didClearProxy = true
            }
            return preferences
        }
    }

    public func save(_ preferences: AppPreferences) async {
        var sanitized = preferences
        Self.clearProxyCredentials(in: &sanitized)
        guard let data = try? JSONEncoder().encode(sanitized) else { return }
        lock.withLock {
            backing.set(data, forKey: key)
        }
    }

    @discardableResult
    private static func clearProxyCredentials(in preferences: inout AppPreferences) -> Bool {
        let raw = preferences.proxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        let url = raw.contains("://") ? raw : "http://\(raw)"
        if let components = URLComponents(string: url),
           components.percentEncodedUser == nil, components.percentEncodedPassword == nil {
            return false
        }
        preferences.proxyURL = ""
        return true
    }
}
