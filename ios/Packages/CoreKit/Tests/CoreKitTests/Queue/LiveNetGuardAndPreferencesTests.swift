import Network
import XCTest
@testable import CoreKit

private final class FakeNetworkPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (NetworkPathSnapshot) -> Void)?
    private var queue: DispatchQueue?
    private(set) var didStart = false
    private(set) var didCancel = false

    func start(queue: DispatchQueue, handler: @escaping @Sendable (NetworkPathSnapshot) -> Void) {
        lock.lock()
        self.queue = queue
        self.handler = handler
        self.didStart = true
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        self.didCancel = true
        self.handler = nil
        lock.unlock()
    }

    func emit(_ snapshot: NetworkPathSnapshot) {
        let (targetQueue, targetHandler): (DispatchQueue?, (@Sendable (NetworkPathSnapshot) -> Void)?) = lock.withLock {
            (queue, handler)
        }
        guard let targetHandler else { return }
        if let targetQueue {
            targetQueue.async {
                targetHandler(snapshot)
            }
        } else {
            targetHandler(snapshot)
        }
    }
}

private extension LiveNetGuard {
    // Deliver both paths in one actor turn so the grace task cannot expire
    // between transitions, even if the CI runner deschedules this thread.
    func simulateBriefWiFiFlap() -> Task<Void, Never>? {
        simulatePathSnapshot(NetworkPathSnapshot(isSatisfied: true, usesWiFi: true))
        let expiry = forgetDeclineTask
        simulatePathSnapshot(NetworkPathSnapshot(isSatisfied: true, usesCellular: true, isExpensive: true))
        return expiry
    }

    func simulateStableWiFi() -> Task<Void, Never>? {
        simulatePathSnapshot(NetworkPathSnapshot(isSatisfied: true, usesWiFi: true))
        return forgetDeclineTask
    }
}

final class LiveNetGuardAndPreferencesTests: XCTestCase {
    private func waitUntil(timeout: TimeInterval = 2.0, condition: @escaping () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for condition after \(timeout)s")
    }

    func testFirstConfirmedWiFiWakesRecoveryDespiteMatchingPlaceholder() async throws {
        let guardService = LiveNetGuard(policy: .wifiOnly, pathMonitor: FakeNetworkPathMonitor())
        let network: any NetGuard = guardService
        var events = await network.stateStream().makeAsyncIterator()
        let initial = await events.next()
        XCTAssertEqual(initial, .wifi)
        let before = await network.canAutoResumeDownloads
        XCTAssertFalse(before)

        await guardService.simulatePathSnapshot(NetworkPathSnapshot(isSatisfied: true, usesWiFi: true))
        let confirmed = await network.canAutoResumeDownloads
        XCTAssertTrue(confirmed)
        // A distinct second update keeps the test bounded if the first is lost.
        await guardService.simulatePathState(.offline)
        let first = await events.next()
        XCTAssertEqual(first, .wifi)
    }

    func testFakePathProviderClassifiesWiFiVariantsCellularAndInitialUnknownState() async throws {
        let monitor = FakeNetworkPathMonitor()
        let guardService = LiveNetGuard(
            policy: .ask,
            startMonitor: true,
            consentForgetDelaySeconds: 0.05,
            pathMonitor: monitor
        )
        XCTAssertTrue(monitor.didStart)

        // 1. Initial unknown state (before first monitor callback) must NOT be treated as cellular or blocked.
        var state = await guardService.currentState()
        var blocked = await guardService.isBlocked
        var allowsCellular = await guardService.allowsCellularAccess
        XCTAssertEqual(state, .wifi)
        XCTAssertFalse(blocked)
        XCTAssertFalse(allowsCellular)

        // 2. Wi-Fi only -> .wifi, not blocked.
        monitor.emit(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFi: true,
            availableInterfaceTypes: [.wifi]
        ))
        try await Task.sleep(nanoseconds: 30_000_000)
        state = await guardService.currentState()
        blocked = await guardService.isBlocked
        XCTAssertEqual(state, .wifi)
        XCTAssertFalse(blocked)

        // 3. Wi-Fi + cellular available (including dual-path Wi-Fi Assist) -> .wifi, not blocked.
        monitor.emit(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFi: true,
            usesCellular: false,
            availableInterfaceTypes: [.wifi, .cellular]
        ))
        try await Task.sleep(nanoseconds: 30_000_000)
        state = await guardService.currentState()
        blocked = await guardService.isBlocked
        XCTAssertEqual(state, .wifi)
        XCTAssertFalse(blocked)

        monitor.emit(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFi: true,
            usesCellular: true,
            availableInterfaceTypes: [.wifi, .cellular],
            isExpensive: true
        ))
        try await Task.sleep(nanoseconds: 30_000_000)
        state = await guardService.currentState()
        blocked = await guardService.isBlocked
        XCTAssertEqual(state, .wifi)
        XCTAssertFalse(blocked)

        // 4. Expensive Wi-Fi (Personal Hotspot / portable 5G Wi-Fi router / VPN) -> .wifi, not blocked.
        monitor.emit(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFi: true,
            availableInterfaceTypes: [.wifi, .cellular],
            isExpensive: true,
            isConstrained: false
        ))
        try await Task.sleep(nanoseconds: 30_000_000)
        state = await guardService.currentState()
        blocked = await guardService.isBlocked
        XCTAssertEqual(state, .wifi)
        XCTAssertFalse(blocked)

        // 5. Constrained Wi-Fi (Low Data Mode on Wi-Fi) -> .wifi, not blocked.
        monitor.emit(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFi: true,
            availableInterfaceTypes: [.wifi, .cellular],
            isExpensive: true,
            isConstrained: true
        ))
        try await Task.sleep(nanoseconds: 30_000_000)
        state = await guardService.currentState()
        blocked = await guardService.isBlocked
        XCTAssertEqual(state, .wifi)
        XCTAssertFalse(blocked)

        // 6. Wired Ethernet (even expensive/constrained with cellular available) -> .wifi, not blocked.
        monitor.emit(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiredEthernet: true,
            availableInterfaceTypes: [.wiredEthernet, .cellular],
            isExpensive: true,
            isConstrained: true
        ))
        try await Task.sleep(nanoseconds: 30_000_000)
        state = await guardService.currentState()
        blocked = await guardService.isBlocked
        XCTAssertEqual(state, .wifi)
        XCTAssertFalse(blocked)

        // 7. Unsatisfied path (even with cellular/expensive flags) -> .offline, not blocked.
        monitor.emit(NetworkPathSnapshot(
            isSatisfied: false,
            usesCellular: true,
            availableInterfaceTypes: [.cellular],
            isExpensive: true
        ))
        try await waitUntil { await guardService.currentState() == .offline }
        blocked = await guardService.isBlocked
        XCTAssertFalse(blocked)

        // 8. Cellular only -> .cellular, blocked under .ask and .wifiOnly.
        monitor.emit(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFi: false,
            usesWiredEthernet: false,
            usesCellular: true,
            availableInterfaceTypes: [.cellular],
            isExpensive: true
        ))
        try await waitUntil { await guardService.currentState() == .cellular }
        blocked = await guardService.isBlocked
        allowsCellular = await guardService.allowsCellularAccess
        XCTAssertTrue(blocked)
        XCTAssertFalse(allowsCellular)

        // 9. Back to expensive + constrained Wi-Fi -> immediately unblocked.
        monitor.emit(NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFi: true,
            availableInterfaceTypes: [.wifi, .cellular],
            isExpensive: true,
            isConstrained: true
        ))
        try await waitUntil { await guardService.currentState() == .wifi }
        blocked = await guardService.isBlocked
        XCTAssertFalse(blocked)
    }

    func testNetGuardRemembersCellularDeclineAcrossPathUpdatesOfflineAndSamePolicySave() async throws {
        let monitor = FakeNetworkPathMonitor()
        let guardService = LiveNetGuard(
            policy: .ask,
            startMonitor: true,
            consentForgetDelaySeconds: 0.15,
            pathMonitor: monitor
        )

        var events = await guardService.stateStream().makeAsyncIterator()
        _ = await events.next() // Initial placeholder
        monitor.emit(NetworkPathSnapshot(
            isSatisfied: true,
            usesCellular: true,
            availableInterfaceTypes: [.cellular],
            isExpensive: true
        ))
        let initialCellular = await events.next()
        XCTAssertEqual(initialCellular, .cellular)

        var declined = await guardService.hasDeclinedCellularPrompt
        XCTAssertFalse(declined)

        // User declines cellular ("Wait for Wi-Fi").
        await guardService.recordCellularDeclined()
        declined = await guardService.hasDeclinedCellularPrompt
        let blocked = await guardService.isBlocked
        var allowsCellular = await guardService.allowsCellularAccess
        XCTAssertTrue(declined)
        XCTAssertTrue(blocked)
        XCTAssertFalse(allowsCellular)

        // Repeated cellular updates, offline->cellular flicker, and no-op setPolicy(.ask) keep decline remembered.
        monitor.emit(NetworkPathSnapshot(isSatisfied: false, usesCellular: true))
        let offline = await events.next()
        XCTAssertEqual(offline, .offline)
        monitor.emit(NetworkPathSnapshot(isSatisfied: true, usesCellular: true, isExpensive: true))
        let restoredCellular = await events.next()
        XCTAssertEqual(restoredCellular, .cellular)
        await guardService.setPolicy(.ask)

        declined = await guardService.hasDeclinedCellularPrompt
        XCTAssertTrue(declined)

        // A brief Wi-Fi flap must cancel the pending expiry.
        let first = await guardService.simulateBriefWiFiFlap()
        let cancelled = try XCTUnwrap(first)
        await cancelled.value
        XCTAssertTrue(cancelled.isCancelled)
        declined = await guardService.hasDeclinedCellularPrompt
        XCTAssertTrue(declined)

        // Stable Wi-Fi must let a new grace period expire.
        let second = await guardService.simulateStableWiFi()
        let expiry = try XCTUnwrap(second)
        await expiry.value
        XCTAssertFalse(expiry.isCancelled)
        declined = await guardService.hasDeclinedCellularPrompt
        XCTAssertFalse(declined)

        // Explicit cellular consent clears decline and enables allowsCellularAccess.
        await guardService.simulatePathState(.cellular)
        await guardService.recordCellularDeclined()
        await guardService.grantTemporaryCellularConsent()
        declined = await guardService.hasDeclinedCellularPrompt
        allowsCellular = await guardService.allowsCellularAccess
        XCTAssertFalse(declined)
        XCTAssertTrue(allowsCellular)
    }

    func testZeroGraceExpiresBeforeImmediateCellularReturn() async {
        let guardService = LiveNetGuard(policy: .ask, initialState: .cellular, startMonitor: false,
                                        consentForgetDelaySeconds: 0)
        await guardService.grantTemporaryCellularConsent()
        await guardService.simulatePathState(.wifi)
        await guardService.simulatePathState(.cellular)
        let blocked = await guardService.isBlocked
        XCTAssertTrue(blocked)
    }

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

    func testProxyCredentialsRemovedBeforeLoadAndSave() async throws {
        let memory = InMemoryPreferencesBacking()
        let store = UserDefaultsPreferencesStore(backing: memory)
        let key = UserDefaultsPreferencesStore.defaultKey
        let legacy = AppPreferences(nickname: "keep", proxyURL: "http://test:FAKE_ONLY@proxy.invalid:8888")
        memory.set(try JSONEncoder().encode(legacy), forKey: key)

        let loaded = await store.load()
        XCTAssertEqual(loaded, AppPreferences(nickname: "keep"))
        let rewritten = try XCTUnwrap(memory.data(forKey: key))
        XCTAssertFalse(String(decoding: rewritten, as: UTF8.self).contains("FAKE_ONLY"))
        XCTAssertEqual(try JSONDecoder().decode(AppPreferences.self, from: rewritten), loaded)
        XCTAssertTrue(store.consumeProxyResetNotice())
        _ = await store.load()
        XCTAssertFalse(store.consumeProxyResetNotice())

        await store.save(legacy)
        let saved = try XCTUnwrap(memory.data(forKey: key))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("FAKE_ONLY"))
        XCTAssertEqual(try JSONDecoder().decode(AppPreferences.self, from: saved), loaded)
    }

    func testUserDefaultsPreferencesStoreRoundTrip() async {
        // Use an in-memory backing so macOS `swift test` never writes a plist into ~/Library/Preferences/.
        let store = UserDefaultsPreferencesStore.inMemory()
        XCTAssertTrue(store.usesInMemoryBacking)
        XCTAssertFalse(store.usesStandardUserDefaults)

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
