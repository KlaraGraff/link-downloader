import XCTest
@testable import CoreKit

final class LiveNetGuardAndPreferencesTests: XCTestCase {
    func testNetGuardPoliciesAndTemporaryConsent() async throws {
        let guardService = LiveNetGuard(
            policy: .ask,
            initialState: .wifi,
            startMonitor: false,
            consentForgetDelaySeconds: 0.05
        )

        var blocked = await guardService.isBlocked
        XCTAssertFalse(blocked)

        // Transition to cellular under `.ask` -> blocked.
        await guardService.simulatePathState(.cellular)
        blocked = await guardService.isBlocked
        XCTAssertTrue(blocked)

        // Grant temporary cellular consent -> unblocked while on cellular.
        await guardService.grantTemporaryCellularConsent()
        blocked = await guardService.isBlocked
        XCTAssertFalse(blocked)

        // Return to Wi-Fi and wait past grace period -> consent forgotten -> next cellular transition blocks again.
        await guardService.simulatePathState(.wifi)
        try await Task.sleep(nanoseconds: 120_000_000)
        await guardService.simulatePathState(.cellular)
        blocked = await guardService.isBlocked
        XCTAssertTrue(blocked)

        // `.allow` policy never blocks on cellular or constrained.
        await guardService.setPolicy(.allow)
        blocked = await guardService.isBlocked
        XCTAssertFalse(blocked)
        await guardService.simulatePathState(.constrained)
        blocked = await guardService.isBlocked
        XCTAssertFalse(blocked)

        // `.wifiOnly` blocks both cellular and constrained, allows wifi and offline (offline is not metered).
        await guardService.setPolicy(.wifiOnly)
        blocked = await guardService.isBlocked
        XCTAssertTrue(blocked)
        await guardService.simulatePathState(.wifi)
        blocked = await guardService.isBlocked
        XCTAssertFalse(blocked)
    }

    func testNetGuardStateStreamBroadcastsTransitions() async {
        let guardService = LiveNetGuard(policy: .ask, initialState: .wifi, startMonitor: false)
        let stream = await guardService.stateStream()

        let collector = Task<[NetworkPathState], Never> {
            var states: [NetworkPathState] = []
            for await state in stream {
                states.append(state)
                if states.count >= 3 { break }
            }
            return states
        }

        try? await Task.sleep(nanoseconds: 20_000_000)
        await guardService.simulatePathState(.cellular)
        await guardService.simulatePathState(.offline)

        let received = await collector.value
        XCTAssertEqual(received, [.wifi, .cellular, .offline])
    }

    func testUserDefaultsPreferencesStoreRoundTrip() async {
        let suite = "io.github.klaragraff.linkdownloader.tests.\(UUID().uuidString)"
        guard let store = UserDefaultsPreferencesStore(suiteName: suite) else {
            XCTFail("Failed to create UserDefaults suite")
            return
        }
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let defaults = await store.load()
        XCTAssertEqual(defaults, AppPreferences())

        let updated = AppPreferences(
            nickname: "maple",
            themeRawValue: "dark",
            oledDark: true,
            codecPreference: .quality,
            showHDR: false,
            connectionsPerFile: 16,
            maxConcurrentDownloads: 3,
            saveDestination: .both,
            meteredPolicy: .wifiOnly,
            defaultDownloadFlags: DownloadFlags(subtitles: true, cover: true, danmaku: true),
            avatarFilename: "avatar.jpg",
            proxyURL: "socks5://127.0.0.1:1080"
        )
        await store.save(updated)

        let reloaded = await store.load()
        XCTAssertEqual(reloaded, updated)

        // Legacy JSON stored before proxyURL was introduced must still decode cleanly.
        let legacyJSON = """
        {"nickname":"legacy","themeRawValue":"light","oledDark":false,"codecPreference":"compat","showHDR":true,"connectionsPerFile":8,"maxConcurrentDownloads":2,"saveDestination":"photos","meteredPolicy":"ask","defaultDownloadFlags":{"subtitles":true,"cover":false,"danmaku":false,"uploadToCloud":false,"danmakuFPS":60,"danmakuAreaPercent":75}}
        """
        let decodedLegacy = try! JSONDecoder().decode(AppPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.nickname, "legacy")
        XCTAssertEqual(decodedLegacy.proxyURL, "")
    }
}
