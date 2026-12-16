import CoreKit
import Foundation
import XCTest
@testable import LinkDownloader

/// Verifies compile-time `LD_DISTRIBUTION` (`sideload` vs `testflight`) gating on
/// `PythonCoreUpdateService`, Settings UI capability flags, and error-card action plans.
final class DistributionVariantTests: XCTestCase {
    @MainActor
    func testCompileTimeDistributionFlagGatesLiveCoreUpdateServiceAndUI() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-dist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = StoragePaths.temporary(root: tempRoot)
        let (suiteName, defaults) = try AppTestIsolationGuard.makeIsolatedUserDefaults(prefix: "dist")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferencesStore = try XCTUnwrap(UserDefaultsPreferencesStore(suiteName: suiteName))

        let env = AppEnvironment.live(
            paths: paths,
            keychainStore: KeychainStore(inMemoryKeyData: nil),
            preferencesStore: preferencesStore,
            onboardingDefaults: defaults
        )
        try AppTestIsolationGuard.assertIsolatedEnvironment(env, label: "DistributionVariantTests")
        let service = try XCTUnwrap(env.core.coreUpdateService as? PythonCoreUpdateService)
        let settingsVM = SettingsViewModel(
            pythonRuntime: FakePythonRuntime(),
            coreUpdateService: service,
            netGuard: FakeNetGuard(),
            preferencesStore: FakePreferencesStore()
        )
        let outdatedError = ParseErrorInfo(
            title: "解析失败",
            body: "网站可能已改版",
            isOutdated: true
        )
        let plan = ErrorCardActionPlan(
            error: outdatedError,
            allowsOnlineCoreUpdate: AppEnvironment.distribution.allowsOnlineCoreUpdate
        )

        #if LD_DISTRIBUTION_TESTFLIGHT
        XCTAssertEqual(AppEnvironment.distribution, .testflight)
        XCTAssertFalse(service.allowsOnlineCoreUpdate)
        XCTAssertFalse(settingsVM.allowsOnlineCoreUpdate)
        XCTAssertFalse(settingsVM.allowsSideloadAppUpdateCheck)
        XCTAssertFalse(plan.showsCheckCoreUpdate)

        do {
            _ = try await service.checkLatest(channel: .stable)
            XCTFail("TestFlight build must reject checkLatest")
        } catch let PythonBridgeError.remoteError(code, _) {
            XCTAssertEqual(code, PythonCoreUpdateService.onlineUpdateDisabledCode)
        }

        do {
            _ = try await service.installUpdate(channel: .stable) { _ in }
            XCTFail("TestFlight build must reject installUpdate")
        } catch let PythonBridgeError.remoteError(code, _) {
            XCTAssertEqual(code, PythonCoreUpdateService.onlineUpdateDisabledCode)
        }
        #else
        XCTAssertEqual(AppEnvironment.distribution, .sideload)
        XCTAssertTrue(service.allowsOnlineCoreUpdate)
        XCTAssertTrue(settingsVM.allowsOnlineCoreUpdate)
        XCTAssertTrue(settingsVM.allowsSideloadAppUpdateCheck)
        XCTAssertTrue(plan.showsCheckCoreUpdate)
        #endif

        // Verify explicit UI gating in both variants regardless of current build config.
        let testflightPlan = ErrorCardActionPlan(error: outdatedError, allowsOnlineCoreUpdate: false)
        XCTAssertFalse(testflightPlan.showsCheckCoreUpdate)
        let sideloadPlan = ErrorCardActionPlan(error: outdatedError, allowsOnlineCoreUpdate: true)
        XCTAssertTrue(sideloadPlan.showsCheckCoreUpdate)

        let tfVM = SettingsViewModel(distribution: .testflight)
        XCTAssertFalse(tfVM.allowsOnlineCoreUpdate)
        XCTAssertFalse(tfVM.allowsSideloadAppUpdateCheck)
        let slVM = SettingsViewModel(distribution: .sideload)
        XCTAssertTrue(slVM.allowsOnlineCoreUpdate)
        XCTAssertTrue(slVM.allowsSideloadAppUpdateCheck)
    }

    func testInfoPlistDistributionMatchesCompileTimeVariant() {
        let plistDist = Bundle.main.object(forInfoDictionaryKey: "LDDistribution") as? String
        #if LD_DISTRIBUTION_TESTFLIGHT
        XCTAssertEqual(plistDist, "testflight")
        #else
        XCTAssertEqual(plistDist, "sideload")
        #endif
    }
}
