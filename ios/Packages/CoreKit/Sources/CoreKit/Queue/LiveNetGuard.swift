import Foundation
import Network

/// Value snapshot of an `NWPath` so path classification and monitor delivery can be unit-tested deterministically.
public struct NetworkPathSnapshot: Sendable, Equatable {
    public let isSatisfied: Bool
    public let usesWiFi: Bool
    public let usesWiredEthernet: Bool
    public let usesCellular: Bool
    public let availableInterfaceTypes: Set<NWInterface.InterfaceType>
    public let isExpensive: Bool
    public let isConstrained: Bool

    public init(
        isSatisfied: Bool,
        usesWiFi: Bool = false,
        usesWiredEthernet: Bool = false,
        usesCellular: Bool = false,
        availableInterfaceTypes: Set<NWInterface.InterfaceType> = [],
        isExpensive: Bool = false,
        isConstrained: Bool = false
    ) {
        self.isSatisfied = isSatisfied
        self.usesWiFi = usesWiFi
        self.usesWiredEthernet = usesWiredEthernet
        self.usesCellular = usesCellular
        self.availableInterfaceTypes = availableInterfaceTypes
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }

    public init(path: NWPath) {
        self.isSatisfied = (path.status == .satisfied)
        self.usesWiFi = path.usesInterfaceType(.wifi)
        self.usesWiredEthernet = path.usesInterfaceType(.wiredEthernet)
        self.usesCellular = path.usesInterfaceType(.cellular)
        self.availableInterfaceTypes = Set(path.availableInterfaces.map(\.type))
        self.isExpensive = path.isExpensive
        self.isConstrained = path.isConstrained
    }
}

/// Injectable monitor seam wrapping `NWPathMonitor` so tests can feed deterministic path snapshots.
public protocol NetworkPathMonitoring: AnyObject, Sendable {
    func start(queue: DispatchQueue, handler: @escaping @Sendable (NetworkPathSnapshot) -> Void)
    func cancel()
}

private final class NWPathMonitorAdapter: NetworkPathMonitoring, @unchecked Sendable {
    private let monitor = NWPathMonitor()

    func start(queue: DispatchQueue, handler: @escaping @Sendable (NetworkPathSnapshot) -> Void) {
        monitor.pathUpdateHandler = { path in
            handler(NetworkPathSnapshot(path: path))
        }
        monitor.start(queue: queue)
    }

    func cancel() {
        monitor.cancel()
    }
}

/// `NWPathMonitor`-backed cellular network guard (PLAN.md §8 / §15.2).
/// Only classifies a satisfied path as `.cellular` when it actively uses `.cellular` and not `.wifi`/`.wiredEthernet`
/// (preventing expensive/hotspot Wi-Fi, Low Data Mode Wi-Fi, or available-but-inactive cellular interfaces from prompting).
/// Supports `ask` / `allow` / `wifiOnly` policies, temporary cellular consent, and remembering "wait for Wi-Fi" declines.
public actor LiveNetGuard: NetGuard {
    private var currentPolicy: MeteredNetworkPolicy
    private var pathState: NetworkPathState
    private var hasReceivedPathUpdate: Bool
    private var temporaryCellularConsent: Bool = false
    private var declinedCellularPrompt: Bool = false
    private var forgetConsentTask: Task<Void, Never>?
    private(set) var forgetDeclineTask: Task<Void, Never>?
    private let consentForgetDelayNanoseconds: UInt64

    private let monitorQueue: DispatchQueue
    private var pathMonitor: (any NetworkPathMonitoring)?
    private var continuations: [UUID: AsyncStream<NetworkPathState>.Continuation] = [:]

    public init(
        policy: MeteredNetworkPolicy = .ask,
        initialState: NetworkPathState = .wifi,
        startMonitor: Bool = true,
        consentForgetDelaySeconds: Double = 60.0,
        pathMonitor: (any NetworkPathMonitoring)? = nil
    ) {
        self.currentPolicy = policy
        self.pathState = initialState
        self.hasReceivedPathUpdate = !startMonitor && pathMonitor == nil
        self.consentForgetDelayNanoseconds = UInt64(max(0, consentForgetDelaySeconds) * 1_000_000_000)
        self.monitorQueue = DispatchQueue(label: "io.github.klaragraff.linkdownloader.netguard", qos: .utility)

        let effectiveMonitor: (any NetworkPathMonitoring)? = pathMonitor ?? (startMonitor ? NWPathMonitorAdapter() : nil)
        if let effectiveMonitor {
            self.pathMonitor = effectiveMonitor
            effectiveMonitor.start(queue: monitorQueue) { [weak self] snapshot in
                let mapped = Self.mapSnapshot(snapshot)
                Task { [weak self] in
                    await self?.receiveMonitorState(mapped)
                }
            }
        }
    }

    deinit {
        pathMonitor?.cancel()
        forgetConsentTask?.cancel()
        forgetDeclineTask?.cancel()
        for continuation in continuations.values {
            continuation.finish()
        }
    }

    // MARK: - NetGuard Protocol

    public var policy: MeteredNetworkPolicy {
        currentPolicy
    }

    public var canAutoResumeDownloads: Bool {
        hasReceivedPathUpdate && (pathState == .wifi || (pathState != .offline && currentPolicy == .allow))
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

    public var allowsCellularAccess: Bool {
        switch currentPolicy {
        case .allow:
            return true
        case .wifiOnly:
            return false
        case .ask:
            return temporaryCellularConsent
        }
    }

    public var hasDeclinedCellularPrompt: Bool {
        declinedCellularPrompt
    }

    public func currentState() async -> NetworkPathState {
        pathState
    }

    public func setPolicy(_ policy: MeteredNetworkPolicy) async {
        let changed = (policy != currentPolicy)
        currentPolicy = policy
        if policy == .wifiOnly {
            temporaryCellularConsent = false
        }
        if changed {
            declinedCellularPrompt = false
            forgetDeclineTask?.cancel()
            forgetDeclineTask = nil
            broadcast(pathState)
        }
    }

    public func recordCellularDeclined() async {
        declinedCellularPrompt = true
        temporaryCellularConsent = false
        forgetConsentTask?.cancel()
        forgetConsentTask = nil
        forgetDeclineTask?.cancel()
        forgetDeclineTask = nil
    }

    public func clearCellularDeclined() async {
        declinedCellularPrompt = false
        forgetDeclineTask?.cancel()
        forgetDeclineTask = nil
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
        declinedCellularPrompt = false
        forgetConsentTask?.cancel()
        forgetConsentTask = nil
        forgetDeclineTask?.cancel()
        forgetDeclineTask = nil
        broadcast(pathState)
    }

    /// Manually updates path state (primarily for deterministic unit tests when `startMonitor == false`).
    public func simulatePathState(_ newState: NetworkPathState) {
        receiveMonitorState(newState)
    }

    /// Manually injects a `NetworkPathSnapshot` (for deterministic unit tests).
    public func simulatePathSnapshot(_ snapshot: NetworkPathSnapshot) {
        receiveMonitorState(Self.mapSnapshot(snapshot))
    }

    // MARK: - Internals

    private func receiveMonitorState(_ newState: NetworkPathState) {
        // The first real Wi-Fi report confirms the placeholder and must wake recovery.
        let changed = !hasReceivedPathUpdate || newState != pathState
        hasReceivedPathUpdate = true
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
            if declinedCellularPrompt && forgetDeclineTask == nil {
                let delay = consentForgetDelayNanoseconds
                if delay == 0 {
                    declinedCellularPrompt = false
                } else {
                    forgetDeclineTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: delay)
                        guard !Task.isCancelled else { return }
                        await self?.clearDeclinedPromptFromGracePeriod()
                    }
                }
            }
        } else if newState == .cellular || newState == .constrained {
            // Re-entered metered network before the grace period elapsed: keep existing consent or decline.
            forgetConsentTask?.cancel()
            forgetConsentTask = nil
            forgetDeclineTask?.cancel()
            forgetDeclineTask = nil
        }

        if changed {
            broadcast(newState)
        }
    }

    private func clearTemporaryConsent() {
        forgetConsentTask = nil
        guard pathState == .wifi else { return }
        temporaryCellularConsent = false
    }

    private func clearDeclinedPromptFromGracePeriod() {
        forgetDeclineTask = nil
        guard pathState == .wifi else { return }
        declinedCellularPrompt = false
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func broadcast(_ state: NetworkPathState) {
        for continuation in continuations.values {
            continuation.yield(state)
        }
    }

    public static func mapSnapshot(_ snapshot: NetworkPathSnapshot) -> NetworkPathState {
        guard snapshot.isSatisfied else {
            return .offline
        }
        if snapshot.usesWiFi || snapshot.usesWiredEthernet {
            return .wifi
        }
        if snapshot.usesCellular {
            return .cellular
        }
        return .wifi
    }

    public static func mapPath(_ path: NWPath) -> NetworkPathState {
        mapSnapshot(NetworkPathSnapshot(path: path))
    }
}
