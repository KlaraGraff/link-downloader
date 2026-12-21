import CoreKit
import Foundation
import MediaKit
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
    static func assertIsolatedURL(
        _ url: URL,
        label: String = "data path",
        homes: [String]? = nil,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> String {
        let resolved = resolvePath(url)
        let tempRoot = resolvePath(temporaryDirectory)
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
        for home in homes ?? realHomeDirectories() {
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

    static func assertIsolatedStoragePaths(
        _ paths: StoragePaths,
        label: String = "StoragePaths",
        homes: [String]? = nil,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) throws {
        for (name, url) in [
            ("applicationSupport", paths.applicationSupport),
            ("documents", paths.documents),
            ("caches", paths.caches),
            ("pythonVideoDownloaderDir", paths.pythonVideoDownloaderDir),
            ("iosDatabaseURL", paths.iosDatabaseURL),
            ("panDataDir", paths.panDataDir),
        ] {
            try assertIsolatedURL(url, label: "\(label).\(name)", homes: homes, temporaryDirectory: temporaryDirectory)
        }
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
    func testLaunchModeForEveryBuildAndMarkerCombination() {
        for allowsTesting in [false, true] {
            for ui in [false, true] {
                for configuration in [false, true] {
                    for testClass in [false, true] {
                        let mode = AppLaunchMode.resolve(
                            allowsTesting: allowsTesting,
                            arguments: ui ? ["-LD_UITEST_ISOLATED"] : [],
                            environment: configuration ? ["XCTestConfigurationFilePath": ""] : [:],
                            hasXCTestCase: testClass
                        )
                        let expected: AppLaunchMode
                        if allowsTesting && ui {
                            expected = .uiTest
                        } else if allowsTesting && (configuration || testClass) {
                            expected = .testHost
                        } else {
                            expected = .live
                        }
                        XCTAssertEqual(mode, expected, "testing=\(allowsTesting), UI=\(ui), config=\(configuration), class=\(testClass)")
                    }
                }
            }
        }
    }

    @MainActor
    func testIsolatedRouterUsesSuiteAndTemporaryCachesWithoutRestoring() throws {
        XCTAssertEqual(AppLaunchMode.current, .testHost)
        let classOnly = AppLaunchMode.resolve(
            allowsTesting: true, arguments: [], environment: [:], hasXCTestCase: true
        )
        for mode in [classOnly, .uiTest] {
            let (suite, defaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "router")
            defer { defaults.removePersistentDomain(forName: suite) }
            let key = AppRouter.persistedDestinationKey
            defaults.set(try JSONEncoder().encode(AppDestination.tasks.persistedState), forKey: key)
            let router = LinkDownloaderApp.makeRouter(mode: mode, suiteName: suite)
            XCTAssertEqual(router.destination, .home)
            XCTAssertEqual(router.torrentCachesDirectory, AppEnvironment.sharedLive.core.paths.caches)
            try AppTestIsolationGuard.assertIsolatedURL(router.torrentCachesDirectory)
            router.navigate(to: .pan)
            let saved = try XCTUnwrap(defaults.data(forKey: key))
            XCTAssertEqual(try JSONDecoder().decode(AppDestination.PersistedState.self, from: saved), AppDestination.pan.persistedState)
        }
    }

    @MainActor
    func testSharedLiveTestHostEnvironmentIsIsolated() throws {
        let env = AppEnvironment.sharedLive
        try AppTestIsolationGuard.assertIsolatedEnvironment(env, label: "sharedLive")
        XCTAssertTrue(env.core.downloadQueue is FakeDownloadQueue)
        XCTAssertTrue(env.core.backgroundTransfer is FakeBackgroundTransfer)
        XCTAssertTrue(env.core.mediaSaver is FakeMediaSaver)
        XCTAssertTrue(env.media.livePhotoWriter is FakeLivePhotoWriter)
        let host = try XCTUnwrap(env.core.hostServices as? HostServicesImpl)
        XCTAssertTrue(host.usesInMemoryKeychainBacking)
        XCTAssertFalse(host.usesSystemKeychainBacking)
    }

    @MainActor
    func testGuardFiresOnLivePathsStandardUserDefaultsRealSuitesAndSystemKeychain() throws {
        let root = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "forbidden-paths")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let temp = root.appendingPathComponent("tmp")
        let paths = StoragePaths(
            applicationSupport: home.appendingPathComponent("Library/Application Support"),
            documents: home.appendingPathComponent("Documents"),
            caches: home.appendingPathComponent("Library/Caches")
        )
        XCTAssertThrowsError(
            try AppTestIsolationGuard.assertIsolatedStoragePaths(paths, homes: [home.path], temporaryDirectory: temp)
        ) { err in
            guard case AppTestIsolationViolation.forbiddenPath = err else {
                return XCTFail("Expected forbiddenPath for simulated live paths, got \(err)")
            }
        }
        for bad in [
            home.appendingPathComponent("Library/Application Support/VideoDownloader"),
            home.appendingPathComponent("Library/Preferences/io.github.linkdownloader.mac.plist"),
            home.appendingPathComponent("Library/Containers/io.github.linkdownloader.mac/Data"),
            home.appendingPathComponent("Library/Group Containers/group.io.github.klaragraff.linkdownloader"),
            home.appendingPathComponent(".config/VideoDownloader"),
        ] {
            XCTAssertThrowsError(try AppTestIsolationGuard.assertIsolatedURL(bad, homes: [home.path], temporaryDirectory: temp)) { err in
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

        let unisolatedEnv = AppEnvironment(onboardingDefaults: .standard)
        XCTAssertThrowsError(try AppTestIsolationGuard.assertIsolatedEnvironment(unisolatedEnv))
    }

    @MainActor
    func testGuardRejectsSystemKeychainWithOtherwiseIsolatedServices() throws {
        let (suiteName, defaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "system-keychain")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Inspect the backing type only. No live service receives this store.
        let systemKeychainEnv = AppEnvironment(keychainStore: KeychainStore(), onboardingDefaults: defaults)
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
        let root = try AppTestIsolationGuard.makeIsolatedTempRoot(prefix: "ui-paths")
        defer { try? FileManager.default.removeItem(at: root) }
        let temp = root.appendingPathComponent("tmp")
        let badDir = root.appendingPathComponent("Library/Application Support/VideoDownloader").path
        XCTAssertNil(LinkDownloaderApp.resolveUITestDataDirectory(overridePath: badDir, tempRoot: temp))

        let traversalDir = temp.appendingPathComponent("../Library/Application Support/VideoDownloader").path
        XCTAssertNil(LinkDownloaderApp.resolveUITestDataDirectory(overridePath: traversalDir, tempRoot: temp))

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
