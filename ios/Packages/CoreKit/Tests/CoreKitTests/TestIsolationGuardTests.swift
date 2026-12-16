import Foundation
import XCTest
@testable import CoreKit

enum TestIsolationViolation: Error, Equatable, CustomStringConvertible {
    case forbiddenPath(label: String, resolvedPath: String, forbiddenRoot: String)
    case standardUserDefaults(label: String)
    case forbiddenUserDefaultsSuite(label: String, suiteName: String?)
    case systemKeychain(label: String)

    var description: String {
        switch self {
        case let .forbiddenPath(label, resolvedPath, forbiddenRoot):
            return "Test isolation violation: \(label) resolved to real user data path '\(resolvedPath)' (forbidden '\(forbiddenRoot)')."
        case let .standardUserDefaults(label):
            return "Test isolation violation: \(label) uses real UserDefaults.standard."
        case let .forbiddenUserDefaultsSuite(label, suiteName):
            return "Test isolation violation: \(label) uses real/missing UserDefaults suite '\(suiteName ?? "<nil>")'."
        case let .systemKeychain(label):
            return "Test isolation violation: \(label) uses the real system Keychain instead of InMemoryKeychainBacking."
        }
    }
}

enum CoreKitTestIsolationGuard {
    static let forbiddenSuiteNames: Set<String> = [
        "io.github.linkdownloader.mac",
        "io.github.klaragraff.linkdownloader",
        "group.io.github.klaragraff.linkdownloader",
    ]

    static func realHomeDirectories() -> [String] {
        var homes: [String] = []
        func appendUnique(_ raw: String) {
            let resolved = URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
            if !resolved.isEmpty && !homes.contains(resolved) {
                homes.append(resolved)
            }
        }
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            appendUnique(String(cString: dir))
        }
        appendUnique(NSHomeDirectory())
        return homes
    }

    private static func isSameOrChild(_ candidate: String, of root: String) -> Bool {
        if candidate == root { return true }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return candidate.hasPrefix(prefix)
    }

    private static func resolvePath(_ url: URL) -> String {
        var current = url.standardizedFileURL
        let fm = FileManager.default
        for _ in 0..<16 {
            let resolved = current.resolvingSymlinksInPath().standardizedFileURL
            if resolved.path != current.path {
                current = resolved
                continue
            }
            // `URL.resolvingSymlinksInPath()` leaves dangling symlinks unresolved (e.g. under iOS
            // Simulator where real user subdirs do not exist); expand via `destinationOfSymbolicLink`.
            var probe = current
            var tail: [String] = []
            var expanded: URL?
            while probe.path != "/" && !probe.path.isEmpty {
                if let dest = try? fm.destinationOfSymbolicLink(atPath: probe.path) {
                    var base = dest.hasPrefix("/")
                        ? URL(fileURLWithPath: dest)
                        : probe.deletingLastPathComponent().appendingPathComponent(dest)
                    for component in tail.reversed() {
                        base.appendPathComponent(component)
                    }
                    expanded = base.standardizedFileURL
                    break
                }
                tail.append(probe.lastPathComponent)
                probe.deleteLastPathComponent()
            }
            if let expanded, expanded.path != current.path {
                current = expanded
                continue
            }
            break
        }
        return current.path
    }

    @discardableResult
    static func assertIsolatedURL(
        _ url: URL,
        label: String = "data path",
        extraRealHomes: [URL] = []
    ) throws -> String {
        let resolved = resolvePath(url)
        let tempRoot = resolvePath(FileManager.default.temporaryDirectory)
        // Paths inside the process temp directory are explicitly allowed (even on iOS Simulator where tmp sits under NSHomeDirectory).
        if isSameOrChild(resolved, of: tempRoot) {
            return resolved
        }

        var homes = realHomeDirectories()
        for h in extraRealHomes {
            let p = resolvePath(h)
            if !homes.contains(p) { homes.append(p) }
        }

        let forbiddenSubtrees = [
            "Library/Application Support",
            "Library/Preferences",
            "Library/Containers",
            "Library/Group Containers",
            "Library/Caches",
            "Documents",
            "VideoDownloader",
            "PanDL",
            ".config/VideoDownloader",
            ".config/LinkDownloader",
            ".config/PanDL",
            "Downloads/链接解析下载器",
        ]
        let forbiddenExact = [
            "",
            ".config",
            ".local/share",
            ".cache",
        ]

        for home in homes {
            let homeURL = URL(fileURLWithPath: home, isDirectory: true)
            for rel in forbiddenSubtrees {
                let forbidden = resolvePath(homeURL.appendingPathComponent(rel))
                if isSameOrChild(resolved, of: forbidden) {
                    throw TestIsolationViolation.forbiddenPath(
                        label: label,
                        resolvedPath: resolved,
                        forbiddenRoot: forbidden
                    )
                }
            }
            for rel in forbiddenExact {
                let forbidden = rel.isEmpty ? home : resolvePath(homeURL.appendingPathComponent(rel))
                if resolved == forbidden {
                    throw TestIsolationViolation.forbiddenPath(
                        label: label,
                        resolvedPath: resolved,
                        forbiddenRoot: forbidden
                    )
                }
            }
        }
        return resolved
    }

    static func assertIsolatedStoragePaths(_ paths: StoragePaths, label: String = "StoragePaths") throws {
        try assertIsolatedURL(paths.applicationSupport, label: "\(label).applicationSupport")
        try assertIsolatedURL(paths.documents, label: "\(label).documents")
        try assertIsolatedURL(paths.caches, label: "\(label).caches")
        try assertIsolatedURL(paths.pythonVideoDownloaderDir, label: "\(label).pythonVideoDownloaderDir")
        try assertIsolatedURL(paths.iosDatabaseURL, label: "\(label).iosDatabaseURL")
        try assertIsolatedURL(paths.panDataDir, label: "\(label).panDataDir")
    }

    static func assertIsolatedUserDefaults(
        _ defaults: UserDefaults,
        suiteName: String?,
        label: String = "UserDefaults"
    ) throws {
        if defaults === UserDefaults.standard {
            throw TestIsolationViolation.standardUserDefaults(label: label)
        }
        guard let suiteName, !suiteName.isEmpty, !forbiddenSuiteNames.contains(suiteName) else {
            throw TestIsolationViolation.forbiddenUserDefaultsSuite(label: label, suiteName: suiteName)
        }
    }

    static func assertIsolatedPreferencesStore(
        _ store: UserDefaultsPreferencesStore,
        label: String = "UserDefaultsPreferencesStore"
    ) throws {
        if store.usesInMemoryBacking {
            return
        }
        if store.usesStandardUserDefaults {
            throw TestIsolationViolation.standardUserDefaults(label: label)
        }
        guard let suite = store.suiteName, !suite.isEmpty, !forbiddenSuiteNames.contains(suite) else {
            throw TestIsolationViolation.forbiddenUserDefaultsSuite(label: label, suiteName: store.suiteName)
        }
    }

    static func assertIsolatedKeychainStore(
        _ store: KeychainStore,
        label: String = "KeychainStore"
    ) throws {
        if !store.usesInMemoryBacking {
            throw TestIsolationViolation.systemKeychain(label: label)
        }
    }
}

final class TestIsolationGuardTests: XCTestCase {
    func testGuardFiresOnStoragePathsLiveAndRealUserLocations() throws {
        XCTAssertThrowsError(try CoreKitTestIsolationGuard.assertIsolatedStoragePaths(.live(), label: "live")) { err in
            guard case TestIsolationViolation.forbiddenPath = err else {
                return XCTFail("Expected forbiddenPath violation, got \(err)")
            }
        }

        let realHome = URL(fileURLWithPath: try XCTUnwrap(CoreKitTestIsolationGuard.realHomeDirectories().first))
        let forbidden: [URL] = [
            realHome,
            realHome.appendingPathComponent("Library/Application Support/VideoDownloader"),
            realHome.appendingPathComponent("Library/Application Support/LinkDownloader"),
            realHome.appendingPathComponent("Library/Preferences/io.github.linkdownloader.mac.plist"),
            realHome.appendingPathComponent("Library/Containers/io.github.linkdownloader.mac/Data"),
            realHome.appendingPathComponent("Library/Group Containers/group.io.github.klaragraff.linkdownloader"),
            realHome.appendingPathComponent("VideoDownloader"),
            realHome.appendingPathComponent(".config/VideoDownloader"),
            realHome.appendingPathComponent(".config/LinkDownloader"),
            realHome.appendingPathComponent("Downloads/链接解析下载器"),
        ]

        for bad in forbidden {
            XCTAssertThrowsError(
                try CoreKitTestIsolationGuard.assertIsolatedURL(bad, label: "candidate"),
                "Expected guard to fail for \(bad.path)"
            ) { err in
                guard case TestIsolationViolation.forbiddenPath = err else {
                    return XCTFail("Expected forbiddenPath for \(bad.path), got \(err)")
                }
            }
        }
    }

    func testGuardFiresOnSymlinkEscapingTempDirIntoRealData() throws {
        let realHome = URL(fileURLWithPath: try XCTUnwrap(CoreKitTestIsolationGuard.realHomeDirectories().first))
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-corekit-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let target = realHome.appendingPathComponent("Library/Application Support/VideoDownloader")
        let link = tempRoot.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertThrowsError(try CoreKitTestIsolationGuard.assertIsolatedURL(link, label: "symlink")) { err in
            guard case TestIsolationViolation.forbiddenPath = err else {
                return XCTFail("Expected forbiddenPath for escaping symlink, got \(err)")
            }
        }
    }

    func testGuardFiresOnStandardUserDefaultsRealSuitesAndSystemKeychain() throws {
        XCTAssertThrowsError(
            try CoreKitTestIsolationGuard.assertIsolatedUserDefaults(.standard, suiteName: nil)
        ) { err in
            XCTAssertEqual(err as? TestIsolationViolation, .standardUserDefaults(label: "UserDefaults"))
        }

        XCTAssertThrowsError(
            try CoreKitTestIsolationGuard.assertIsolatedPreferencesStore(UserDefaultsPreferencesStore())
        ) { err in
            XCTAssertEqual(err as? TestIsolationViolation, .standardUserDefaults(label: "UserDefaultsPreferencesStore"))
        }

        for realSuite in CoreKitTestIsolationGuard.forbiddenSuiteNames {
            let fakeDefaults = UserDefaultsPreferencesStore(
                backing: UserDefaultsPreferencesBacking(userDefaults: .standard, suiteName: realSuite)
            )
            XCTAssertThrowsError(try CoreKitTestIsolationGuard.assertIsolatedPreferencesStore(fakeDefaults))
        }

        XCTAssertThrowsError(
            try CoreKitTestIsolationGuard.assertIsolatedKeychainStore(
                KeychainStore(backing: SystemKeychainBacking())
            )
        ) { err in
            XCTAssertEqual(err as? TestIsolationViolation, .systemKeychain(label: "KeychainStore"))
        }

        XCTAssertThrowsError(
            try CoreKitTestIsolationGuard.assertIsolatedKeychainStore(KeychainStore())
        ) { err in
            XCTAssertEqual(err as? TestIsolationViolation, .systemKeychain(label: "KeychainStore"))
        }
    }

    func testIsolatedTempPathsPreviewPresetsInMemoryStoresPassAndWriteNoPreferencesPlist() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-corekit-iso-\(UUID().uuidString)", isDirectory: true)
        try CoreKitTestIsolationGuard.assertIsolatedStoragePaths(.temporary(root: tempRoot))
        try CoreKitTestIsolationGuard.assertIsolatedStoragePaths(CoreServices.emptyPreview.paths)
        try CoreKitTestIsolationGuard.assertIsolatedStoragePaths(CoreServices.populatedPreview.paths)
        try CoreKitTestIsolationGuard.assertIsolatedKeychainStore(KeychainStore.inMemory())

        let prefsDir = URL(fileURLWithPath: try XCTUnwrap(CoreKitTestIsolationGuard.realHomeDirectories().first))
            .appendingPathComponent("Library/Preferences", isDirectory: true)
        let before = Set((try? FileManager.default.contentsOfDirectory(atPath: prefsDir.path)) ?? [])

        let store = UserDefaultsPreferencesStore.inMemory()
        try CoreKitTestIsolationGuard.assertIsolatedPreferencesStore(store)
        await store.save(AppPreferences(nickname: "isolated-test-user"))
        let loaded = await store.load()
        XCTAssertEqual(loaded.nickname, "isolated-test-user")

        let after = Set((try? FileManager.default.contentsOfDirectory(atPath: prefsDir.path)) ?? [])
        let addedLinkDownloaderPlists = after.subtracting(before).filter {
            $0.localizedCaseInsensitiveContains("linkdownloader") || $0.localizedCaseInsensitiveContains("videodownloader")
        }
        XCTAssertTrue(
            addedLinkDownloaderPlists.isEmpty,
            "In-memory preferences store must not create plists in ~/Library/Preferences: \(addedLinkDownloaderPlists)"
        )
    }
}
