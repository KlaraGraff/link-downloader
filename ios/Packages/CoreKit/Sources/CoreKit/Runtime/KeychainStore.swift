import CryptoKit
import Foundation
import Security

public enum KeychainStoreError: Error, Sendable, Equatable, LocalizedError {
    case keychainFailure(OSStatus)
    case invalidCiphertext
    case invalidVDS1Format
    case keyGenerationFailed

    public var errorDescription: String? {
        switch self {
        case .keychainFailure(let status):
            return "钥匙串操作失败（OSStatus \(status)）"
        case .invalidCiphertext:
            return "密文损坏或认证校验失败"
        case .invalidVDS1Format:
            return "无效的 VDS1 加密数据头"
        case .keyGenerationFailed:
            return "无法生成 AES-256 密钥"
        }
    }
}

/// Abstracts symmetric key persistence so production uses iOS Keychain while unit tests can inject an isolated store.
public protocol KeychainKeyBacking: Sendable {
    func readData(service: String, account: String) throws -> Data?
    func writeData(_ data: Data, service: String, account: String) throws
    func deleteData(service: String, account: String) throws
}

/// System Keychain backing using `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so background wakeups can decrypt cookies.
public final class SystemKeychainBacking: KeychainKeyBacking, @unchecked Sendable {
    private let allowEphemeralFallbackOnMissingEntitlement: Bool
    private let fallbackLock = NSLock()
    private var ephemeralStorage: [String: Data] = [:]

    public init(allowEphemeralFallbackOnMissingEntitlement: Bool = false) {
        self.allowEphemeralFallbackOnMissingEntitlement = allowEphemeralFallbackOnMissingEntitlement
    }

    public func readData(service: String, account: String) throws -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return result as? Data
        case errSecItemNotFound:
            return fallbackRead(service: service, account: account)
        case errSecMissingEntitlement where allowEphemeralFallbackOnMissingEntitlement:
            return fallbackRead(service: service, account: account)
        default:
            throw KeychainStoreError.keychainFailure(status)
        }
    }

    public func writeData(_ data: Data, service: String, account: String) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecMissingEntitlement && allowEphemeralFallbackOnMissingEntitlement {
            fallbackWrite(data, service: service, account: account)
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainStoreError.keychainFailure(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData] = data
        addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }
        if addStatus == errSecMissingEntitlement && allowEphemeralFallbackOnMissingEntitlement {
            fallbackWrite(data, service: service, account: account)
            return
        }
        throw KeychainStoreError.keychainFailure(addStatus)
    }

    public func deleteData(service: String, account: String) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            fallbackDelete(service: service, account: account)
            return
        }
        if status == errSecMissingEntitlement && allowEphemeralFallbackOnMissingEntitlement {
            fallbackDelete(service: service, account: account)
            return
        }
        throw KeychainStoreError.keychainFailure(status)
    }

    private func cacheKey(service: String, account: String) -> String {
        "\(service)::\(account)"
    }

    private func fallbackRead(service: String, account: String) -> Data? {
        guard allowEphemeralFallbackOnMissingEntitlement else { return nil }
        fallbackLock.lock()
        defer { fallbackLock.unlock() }
        return ephemeralStorage[cacheKey(service: service, account: account)]
    }

    private func fallbackWrite(_ data: Data, service: String, account: String) {
        fallbackLock.lock()
        ephemeralStorage[cacheKey(service: service, account: account)] = data
        fallbackLock.unlock()
    }

    private func fallbackDelete(service: String, account: String) {
        fallbackLock.lock()
        ephemeralStorage.removeValue(forKey: cacheKey(service: service, account: account))
        fallbackLock.unlock()
    }
}

/// Deterministic in-memory backing for unit tests and preview environments.
public final class InMemoryKeychainBacking: KeychainKeyBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init(initialData: [String: Data] = [:]) {
        self.storage = initialData
    }

    public func readData(service: String, account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage["\(service)::\(account)"]
    }

    public func writeData(_ data: Data, service: String, account: String) throws {
        lock.lock()
        storage["\(service)::\(account)"] = data
        lock.unlock()
    }

    public func deleteData(service: String, account: String) throws {
        lock.lock()
        storage.removeValue(forKey: "\(service)::\(account)")
        lock.unlock()
    }
}

/// AES-256-GCM credential cipher backed by iOS Keychain (`AfterFirstUnlockThisDeviceOnly`).
/// Output wire layout is `nonce (12B) || ciphertext || tag (16B)` matching Android `SecureStore.kt`
/// and Python `app/secure_store.py` (`VDS1` magic prefix added by `secure_store.protect`).
public final class KeychainStore: @unchecked Sendable {
    public static let vds1Magic = Data("VDS1".utf8)
    public static let vds0Magic = Data("VDS0".utf8)

    private let service: String
    private let cryptoKeyAccount: String
    private let backing: any KeychainKeyBacking
    private let lock = NSLock()
    private var cachedKey: SymmetricKey?

    public init(
        service: String = StoragePaths.Keychain.service,
        cryptoKeyAccount: String = StoragePaths.Keychain.pythonCryptoKeyAccount,
        backing: any KeychainKeyBacking = SystemKeychainBacking(allowEphemeralFallbackOnMissingEntitlement: true)
    ) {
        self.service = service
        self.cryptoKeyAccount = cryptoKeyAccount
        self.backing = backing
    }

    /// Creates an isolated in-memory store for unit tests and previews (never touches the system Keychain).
    public static func inMemory(
        keyData: Data? = nil,
        service: String = StoragePaths.Keychain.service,
        cryptoKeyAccount: String = StoragePaths.Keychain.pythonCryptoKeyAccount
    ) -> KeychainStore {
        let mem = InMemoryKeychainBacking()
        if let keyData {
            try? mem.writeData(keyData, service: service, account: cryptoKeyAccount)
        }
        return KeychainStore(service: service, cryptoKeyAccount: cryptoKeyAccount, backing: mem)
    }

    /// Returns `true` when backed by `SystemKeychainBacking` (persists keys in the system Keychain).
    public var usesSystemKeychainBacking: Bool {
        backing is SystemKeychainBacking
    }

    /// Returns `true` when backed by `InMemoryKeychainBacking` (never touches the system Keychain).
    public var usesInMemoryBacking: Bool {
        backing is InMemoryKeychainBacking
    }

    /// Encrypts plaintext using AES-256-GCM; returns `nonce (12B) + ciphertext + tag (16B)`.
    public func encrypt(_ plaintext: Data) throws -> Data {
        let key = try loadOrCreateSymmetricKey()
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw KeychainStoreError.invalidCiphertext
        }
        return combined
    }

    /// Decrypts `nonce (12B) + ciphertext + tag (16B)` produced by `encrypt(_:)`.
    public func decrypt(_ combined: Data) throws -> Data {
        guard combined.count >= 12 + 16 else {
            throw KeychainStoreError.invalidCiphertext
        }
        let key = try loadOrCreateSymmetricKey()
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw KeychainStoreError.invalidCiphertext
        }
    }

    /// Convenience wrapper producing full `VDS1` file bytes (`b"VDS1" + combined`) matching `app/secure_store.py`.
    public func protectVDS1(_ plaintext: Data) throws -> Data {
        var out = Data()
        out.reserveCapacity(4 + plaintext.count + 28)
        out.append(Self.vds1Magic)
        out.append(try encrypt(plaintext))
        return out
    }

    /// Convenience wrapper opening full `VDS1` (or `VDS0`) file bytes matching `app/secure_store.py`.
    public func unprotectVDS1(_ blob: Data) throws -> Data {
        guard blob.count >= 4 else {
            throw KeychainStoreError.invalidVDS1Format
        }
        let head = blob.prefix(4)
        let body = Data(blob.dropFirst(4))
        if head == Self.vds0Magic {
            return body
        }
        guard head == Self.vds1Magic else {
            throw KeychainStoreError.invalidVDS1Format
        }
        return try decrypt(body)
    }

    /// Loads or creates a random hex-encoded secret (e.g. 64-hex-char `pan.engine.key`).
    public func loadOrCreateHexSecret(account: String, byteCount: Int = 32) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        if let existing = try backing.readData(service: service, account: account),
           let str = String(data: existing, encoding: .utf8),
           !str.isEmpty {
            return str
        }
        let randomBytes = SymmetricKey(size: .init(bitCount: byteCount * 8))
        let hex = randomBytes.withUnsafeBytes { ptr in
            ptr.map { String(format: "%02x", $0) }.joined()
        }
        try backing.writeData(Data(hex.utf8), service: service, account: account)
        return hex
    }

    public func readSecretString(account: String) throws -> String? {
        guard let data = try backing.readData(service: service, account: account) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func writeSecretString(_ value: String, account: String) throws {
        try backing.writeData(Data(value.utf8), service: service, account: account)
    }

    public func deleteSecret(account: String) throws {
        try backing.deleteData(service: service, account: account)
    }

    private func loadOrCreateSymmetricKey() throws -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        if let cachedKey {
            return cachedKey
        }
        if let existing = try backing.readData(service: service, account: cryptoKeyAccount),
           existing.count == 32 {
            let key = SymmetricKey(data: existing)
            cachedKey = key
            return key
        }
        let newKey = SymmetricKey(size: .bits256)
        let raw = newKey.withUnsafeBytes { Data($0) }
        guard raw.count == 32 else {
            throw KeychainStoreError.keyGenerationFailed
        }
        try backing.writeData(raw, service: service, account: cryptoKeyAccount)
        cachedKey = newKey
        return newKey
    }
}
