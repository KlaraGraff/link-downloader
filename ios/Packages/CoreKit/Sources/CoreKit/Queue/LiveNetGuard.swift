import Foundation
import Network

/// `NWPathMonitor`-backed cellular / constrained network guard (PLAN.md §8 / §15.2).
/// Monitors `isExpensive` and `isConstrained` on a dedicated `.utility` queue and supports
/// `ask` / `allow` / `wifiOnly` policies plus temporary cellular consent (auto-cleared after 60 s on Wi-Fi).
public actor LiveNetGuard: NetGuard {
    private var currentPolicy: MeteredNetworkPolicy
    private var pathState: NetworkPathState
    private var temporaryCellularConsent: Bool = false
    private var forgetConsentTask: Task<Void, Never>?
    private let consentForgetDelayNanoseconds: UInt64

    private let monitorQueue: DispatchQueue
    private var monitor: NWPathMonitor?
    private var continuations: [UUID: AsyncStream<NetworkPathState>.Continuation] = [:]

    public init(
        policy: MeteredNetworkPolicy = .ask,
        initialState: NetworkPathState = .wifi,
        startMonitor: Bool = true,
        consentForgetDelaySeconds: Double = 60.0
    ) {
        self.currentPolicy = policy
        self.pathState = initialState
        self.consentForgetDelayNanoseconds = UInt64(max(0, consentForgetDelaySeconds) * 1_000_000_000)
        self.monitorQueue = DispatchQueue(label: "io.github.klaragraff.linkdownloader.netguard", qos: .utility)

        if startMonitor {
            let monitor = NWPathMonitor()
            self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self] path in
                let mapped = Self.mapPath(path)
                Task { [weak self] in
                    await self?.applyPathState(mapped)
                }
            }
            monitor.start(queue: monitorQueue)
        }
    }

    deinit {
        monitor?.cancel()
        forgetConsentTask?.cancel()
        for continuation in continuations.values {
            continuation.finish()
        }
    }

    // MARK: - NetGuard Protocol

    public var policy: MeteredNetworkPolicy {
        currentPolicy
    }

    public var isBlocked: Bool {
        let metered = (pathState == .cellular || pathState == .constrained)
        guard metered else { return false }
        switch currentPolicy {
        case .allow:
            return false
        case .wifiOnly:
            return true
        case .ask:
            return !temporaryCellularConsent
        }
    }

    public func currentState() async -> NetworkPathState {
        pathState
    }

    public func setPolicy(_ policy: MeteredNetworkPolicy) async {
        currentPolicy = policy
        if policy == .wifiOnly {
            temporaryCellularConsent = false
        }
        broadcast(pathState)
    }

    public func stateStream() async -> AsyncStream<NetworkPathState> {
        let id = UUID()
        let current = pathState
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    // MARK: - Temporary Consent & Test Injection

    /// Grants one-session cellular consent under `.ask` mode; automatically resets after 60 s back on Wi-Fi.
    public func grantTemporaryCellularConsent() {
        temporaryCellularConsent = true
        forgetConsentTask?.cancel()
        forgetConsentTask = nil
        broadcast(pathState)
    }

    /// Manually updates path state (primarily for deterministic unit tests when `startMonitor == false`).
    public func simulatePathState(_ newState: NetworkPathState) {
        applyPathState(newState)
    }

    // MARK: - Internals

    private func applyPathState(_ newState: NetworkPathState) {
        let changed = (newState != pathState)
        pathState = newState

        if newState == .wifi {
            if temporaryCellularConsent && forgetConsentTask == nil {
                let delay = consentForgetDelayNanoseconds
                forgetConsentTask = Task { [weak self] in
                    if delay > 0 {
                        try? await Task.sleep(nanoseconds: delay)
                    }
                    guard !Task.isCancelled else { return }
                    await self?.clearTemporaryConsent()
                }
            }
        } else if newState == .cellular || newState == .constrained {
            // Re-entered metered network before the grace period elapsed: keep existing consent.
            forgetConsentTask?.cancel()
            forgetConsentTask = nil
        }

        if changed {
            broadcast(newState)
        }
    }

    private func clearTemporaryConsent() {
        temporaryCellularConsent = false
        forgetConsentTask = nil
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func broadcast(_ state: NetworkPathState) {
        for continuation in continuations.values {
            continuation.yield(state)
        }
    }

    public static func mapPath(_ path: NWPath) -> NetworkPathState {
        guard path.status == .satisfied else {
            return .offline
        }
        if path.isConstrained {
            return .constrained
        }
        if path.isExpensive {
            return .cellular
        }
        return .wifi
    }
}
