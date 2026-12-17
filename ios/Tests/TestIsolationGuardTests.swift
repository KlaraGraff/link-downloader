import CoreKit
import Foundation
import XCTest
@testable import LinkDownloader

enum AppTestIsolationViolation: Error, Equatable, CustomStringConvertible {
    case forbiddenPath(label: String, resolvedPath: String, forbiddenRoot: String)
    case standardUserDefaults(label: String)
    case forbiddenUserDefaultsSuite(label: String, suiteName: String?)
    case systemKeychain(label: String)

    var description: String {
        switch self {
        case let .forbiddenPath(label, resolvedPath, forbiddenRoot):
            return "Test isolation violation: \(label) resolved to real user/container data path '\(resolvedPath)' (forbidden '\(forbiddenRoot)')."
        case let .standardUserDefaults(label):
            return "Test isolation violation: \(label) uses real UserDefaults.standard."
        case let .forbiddenUserDefaultsSuite(label, suiteName):
            return "Test isolation violation: \(label) uses real/missing UserDefaults suite '\(suiteName ?? "<nil>")'."
        case let .systemKeychain(label):
            return "Test isolation violation: \(label) uses the real system Keychain instead of InMemoryKeychainBacking."
        }
    }
}

enum AppTestIsolationGuard {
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
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func makeIsolatedTempRoot(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-ios-test-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try assertIsolatedURL(dir, label: "temp root (\(prefix))")
        return dir
    }

    static func makeIsolatedUserDefaults(prefix: String) throws -> (suiteName: String, defaults: UserDefaults) {
        let suiteName = "io.github.klaragraff.linkdownloader.test.\(prefix).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw AppTestIsolationViolation.forbiddenUserDefaultsSuite(label: prefix, suiteName: suiteName)
        }
        try assertIsolatedUserDefaults(defaults, suiteName: suiteName, label: prefix)
        return (suiteName, defaults)
    }

    @discardableResult
    static func assertIsolatedURL(_ url: URL, label: String = "data path") throws -> String {
        let resolved = resolvePath(url)
        let tempRoot = resolvePath(FileManager.default.temporaryDirectory)
        if isSameOrChild(resolved, of: tempRoot) {
            return resolved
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
        for home in realHomeDirectories() {
            let homeURL = URL(fileURLWithPath: home, isDirectory: true)
            if resolved == home {
                throw AppTestIsolationViolation.forbiddenPath(label: label, resolvedPath: resolved, forbiddenRoot: home)
            }
            for rel in forbiddenSubtrees {
                let forbidden = resolvePath(homeURL.appendingPathComponent(rel))
                if isSameOrChild(resolved, of: forbidden) {
                    throw AppTestIsolationViolation.forbiddenPath(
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
            throw AppTestIsolationViolation.standardUserDefaults(label: label)
        }
        guard let suiteName, !suiteName.isEmpty, !forbiddenSuiteNames.contains(suiteName) else {
            throw AppTestIsolationViolation.forbiddenUserDefaultsSuite(label: label, suiteName: suiteName)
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
            throw AppTestIsolationViolation.standardUserDefaults(label: label)
        }
        guard let suite = store.suiteName, !suite.isEmpty, !forbiddenSuiteNames.contains(suite) else {
            throw AppTestIsolationViolation.forbiddenUserDefaultsSuite(label: label, suiteName: store.suiteName)
        }
    }

    static func assertIsolatedKeychainStore(
        _ store: KeychainStore,
        label: String = "KeychainStore"
    ) throws {
        if !store.usesInMemoryBacking {
            throw AppTestIsolationViolation.systemKeychain(label: label)
        }
    }

    @MainActor
    static func assertIsolatedEnvironment(_ env: AppEnvironment, label: String = "AppEnvironment") throws {
        try assertIsolatedStoragePaths(env.core.paths, label: "\(label).core.paths")
        if let udStore = env.core.preferencesStore as? UserDefaultsPreferencesStore {
            try assertIsolatedPreferencesStore(udStore, label: "\(label).core.preferencesStore")
        }
        if !env.usesInMemoryKeychain {
            throw AppTestIsolationViolation.systemKeychain(label: "\(label).keychainStore")
        }
        if env.usesStandardOnboardingDefaults {
            throw AppTestIsolationViolation.standardUserDefaults(label: "\(label).onboardingDefaults")
        }
    }
}

final class AppTestIsolationGuardTests: XCTestCase {
    @MainActor
    func testSharedLiveTestHostEnvironmentIsIsolated() throws {
        try AppTestIsolationGuard.assertIsolatedEnvironment(AppEnvironment.sharedLive, label: "sharedLive")
    }

    @MainActor
    func testGuardFiresOnLivePathsStandardUserDefaultsRealSuitesAndSystemKeychain() throws {
        XCTAssertThrowsError(try AppTestIsolationGuard.assertIsolatedStoragePaths(.live())) { err in
            guard case AppTestIsolationViolation.forbiddenPath = err else {
                return XCTFail("Expected forbiddenPath for StoragePaths.live(), got \(err)")
            }
        }

        let realHome = URL(fileURLWithPath: try XCTUnwrap(AppTestIsolationGuard.realHomeDirectories().first))
        for bad in [
            realHome.appendingPathComponent("Library/Application Support/VideoDownloader"),
            realHome.appendingPathComponent("Library/Preferences/io.github.linkdownloader.mac.plist"),
            realHome.appendingPathComponent("Library/Containers/io.github.linkdownloader.mac/Data"),
            realHome.appendingPathComponent("Library/Group Containers/group.io.github.klaragraff.linkdownloader"),
            realHome.appendingPathComponent(".config/VideoDownloader"),
        ] {
            XCTAssertThrowsError(try AppTestIsolationGuard.assertIsolatedURL(bad)) { err in
                guard case AppTestIsolationViolation.forbiddenPath = err else {
                    return XCTFail("Expected forbiddenPath for \(bad.path), got \(err)")
                }
            }
        }

        XCTAssertThrowsError(try AppTestIsolationGuard.assertIsolatedUserDefaults(.standard, suiteName: nil)) { err in
            XCTAssertEqual(err as? AppTestIsolationViolation, .standardUserDefaults(label: "UserDefaults"))
        }

        XCTAssertThrowsError(try AppTestIsolationGuard.assertIsolatedPreferencesStore(UserDefaultsPreferencesStore())) { err in
            XCTAssertEqual(
                err as? AppTestIsolationViolation,
                .standardUserDefaults(label: "UserDefaultsPreferencesStore")
            )
        }

        XCTAssertThrowsError(
            try AppTestIsolationGuard.assertIsolatedKeychainStore(
                KeychainStore(backing: SystemKeychainBacking())
            )
        ) { err in
            XCTAssertEqual(err as? AppTestIsolationViolation, .systemKeychain(label: "KeychainStore"))
        }

        XCTAssertThrowsError(
            try AppTestIsolationGuard.assertIsolatedKeychainStore(KeychainStore())
        ) { err in
            XCTAssertEqual(err as? AppTestIsolationViolation, .systemKeychain(label: "KeychainStore"))
        }

        let unisolatedEnv = AppEnvironment.live()
        XCTAssertThrowsError(try AppTestIsolationGuard.assertIsolatedEnvironment(unisolatedEnv))
    }

    @MainActor
    func testAppEnvironmentLiveDefaultUsesSystemKeychainAndInMemoryIsExplicit() throws {
        let liveEnv = AppEnvironment.live()
        XCTAssertTrue(liveEnv.usesSystemKeychain)
        XCTAssertFalse(liveEnv.usesInMemoryKeychain)

        let hostServices = try XCTUnwrap(liveEnv.core.hostServices as? HostServicesImpl)
        XCTAssertTrue(hostServices.usesSystemKeychainBacking)
        XCTAssertFalse(hostServices.usesInMemoryKeychainBacking)

        // When paths, preferences, and onboarding defaults are isolated but keychainStore is left at its
        // default, assertIsolatedEnvironment must specifically reject it for using the system Keychain.
        let tempRoot = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "live-default-keychain")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let (suiteName, defaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "live-default-keychain")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let systemKeychainEnv = AppEnvironment.live(
            paths: .temporary(root: tempRoot),
            preferencesStore: UserDefaultsPreferencesStore.inMemory(),
            onboardingDefaults: defaults
        )
        XCTAssertTrue(systemKeychainEnv.usesSystemKeychain)
        XCTAssertFalse(systemKeychainEnv.usesInMemoryKeychain)
        XCTAssertThrowsError(
            try AppTestIsolationGuard.assertIsolatedEnvironment(systemKeychainEnv, label: "liveDefaultKeychain")
        ) { err in
            XCTAssertEqual(
                err as? AppTestIsolationViolation,
                .systemKeychain(label: "liveDefaultKeychain.keychainStore")
            )
        }

        // Preview/test initializer and XCTest sharedLive explicitly opt into in-memory Keychain.
        let previewEnv = AppEnvironment()
        XCTAssertTrue(previewEnv.usesInMemoryKeychain)
        XCTAssertFalse(previewEnv.usesSystemKeychain)
        XCTAssertTrue(AppEnvironment.sharedLive.usesInMemoryKeychain)
        XCTAssertFalse(AppEnvironment.sharedLive.usesSystemKeychain)
    }

    @MainActor
    func testUITestIsolatedEnvironmentRejectsNonTempDirAndUsesIsolatedFakes() async throws {
        let realHome = URL(fileURLWithPath: try XCTUnwrap(AppTestIsolationGuard.realHomeDirectories().first))
        let badDir = realHome.appendingPathComponent("Library/Application Support/VideoDownloader").path
        XCTAssertNil(LinkDownloaderApp.resolveUITestDataDirectory(overridePath: badDir))

        let traversalDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("../../Library/Application Support/VideoDownloader").path
        XCTAssertNil(LinkDownloaderApp.resolveUITestDataDirectory(overridePath: traversalDir))

        let env = LinkDownloaderApp.makeUITestIsolatedEnvironment(overridePath: nil)
        defer { try? FileManager.default.removeItem(at: env.core.paths.applicationSupport.deletingLastPathComponent()) }
        try AppTestIsolationGuard.assertIsolatedEnvironment(env, label: "uiTestIsolated")
        XCTAssertFalse(env.checkShouldPresentOnboarding())
        let seeded = await env.core.downloadQueue.tasks()
        XCTAssertEqual(seeded.first?.id, "uitest-task-1")
        let seededPan = try await env.panEngine.listTasks()
        XCTAssertEqual(seededPan.first?.id, "uitest-pan-1")
        XCTAssertEqual(seededPan.first?.status, .running)
    }
}
