import CFNetwork
import CoreKit
import Foundation
import PanKit
import SwiftUI

/// Resolves the effective HTTP/SOCKS5 proxy (manual override or iOS system proxy via `CFNetworkCopySystemProxySettings`)
/// and pushes it to both the embedded Python runtime and the Go Pan/Telegram engine (#45).
enum ProxySyncService {
    private static let supportedSchemes: Set<String> = ["http", "https", "socks5", "socks5h"]

    /// Normalizes a user-entered proxy string; returns `""` when empty (meaning follow system proxy).
    static func normalizeManualProxy(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.lowercased().hasPrefix("socks://") {
            return "socks5://" + trimmed.dropFirst("socks://".count)
        }
        if !trimmed.contains("://") {
            return "http://\(trimmed)"
        }
        return trimmed
    }

    /// Returns a localized validation error message when `raw` is non-empty and malformed; `nil` when valid or empty.
    static func validateManualProxy(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return "代理地址不能包含空格"
        }
        let normalized = normalizeManualProxy(trimmed)
        guard let components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              supportedSchemes.contains(scheme) else {
            return "仅支持 http://、https:// 或 socks5:// 代理地址"
        }
        guard components.percentEncodedUser == nil, components.percentEncodedPassword == nil else {
            return String(localized: "Proxy address cannot contain a username or password", table: "Proxy")
        }
        guard let host = components.host, !host.isEmpty else {
            return "请输入有效的代理主机名或 IP，例如 http://127.0.0.1:7890"
        }
        guard let port = components.port, (1...65535).contains(port) else {
            return "请填写有效的代理端口号（1–65535），例如 127.0.0.1:7890"
        }
        return nil
    }

    /// Reads the current iOS system proxy from `CFNetworkCopySystemProxySettings()`.
    static func readSystemProxy() -> String {
        guard let unmanaged = CFNetworkCopySystemProxySettings() else {
            return ""
        }
        let dict = unmanaged.takeRetainedValue() as? [AnyHashable: Any]
        return parseSystemProxy(from: dict)
    }

    /// Parses a `CFNetworkCopySystemProxySettings` dictionary into a proxy URL (`http://...`, `socks5://...`, or `""`).
    static func parseSystemProxy(from settings: [AnyHashable: Any]?) -> String {
        guard let settings else { return "" }

        if isTruthy(settings["HTTPSEnable"]),
           let host = nonEmptyString(settings["HTTPSProxy"]),
           let port = validPort(settings["HTTPSPort"]) {
            return formatProxyURL(scheme: "http", host: host, port: port)
        }

        let httpEnableKey = kCFNetworkProxiesHTTPEnable as String
        let httpProxyKey = kCFNetworkProxiesHTTPProxy as String
        let httpPortKey = kCFNetworkProxiesHTTPPort as String
        if isTruthy(settings[httpEnableKey] ?? settings["HTTPEnable"]),
           let host = nonEmptyString(settings[httpProxyKey] ?? settings["HTTPProxy"]),
           let port = validPort(settings[httpPortKey] ?? settings["HTTPPort"]) {
            return formatProxyURL(scheme: "http", host: host, port: port)
        }

        if isTruthy(settings["SOCKSEnable"]),
           let host = nonEmptyString(settings["SOCKSProxy"]),
           let port = validPort(settings["SOCKSPort"]) {
            return formatProxyURL(scheme: "socks5", host: host, port: port)
        }

        return ""
    }

    /// Returns the effective proxy URL: normalized manual value if configured, otherwise the system proxy.
    static func resolveEffectiveProxy(
        manualProxy: String,
        systemProxyProvider: () -> String = readSystemProxy
    ) -> String {
        let normalized = normalizeManualProxy(manualProxy)
        if !normalized.isEmpty {
            return normalized
        }
        return systemProxyProvider()
    }

    /// Reads manual/system proxy and pushes the resolved value to both `pythonRuntime` and `panEngine`.
    @discardableResult
    static func sync(
        manualProxy: String? = nil,
        preferencesStore: any PreferencesStore,
        pythonRuntime: any PythonRuntime,
        panEngine: (any PanEngine)?,
        systemProxyProvider: @escaping @Sendable () -> String = readSystemProxy
    ) async -> String {
        let rawManual: String
        if let manualProxy {
            rawManual = manualProxy
        } else {
            rawManual = await preferencesStore.load().proxyURL
        }
        let effective = resolveEffectiveProxy(
            manualProxy: rawManual,
            systemProxyProvider: systemProxyProvider
        )
        await pythonRuntime.setProxy(effective)
        if let panEngine {
            try? await panEngine.tgConfig(proxy: effective)
        }
        return effective
    }

    private static func isTruthy(_ raw: Any?) -> Bool {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.intValue != 0 }
        if let i = raw as? Int { return i != 0 }
        return false
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func validPort(_ raw: Any?) -> Int? {
        let port: Int
        if let i = raw as? Int {
            port = i
        } else if let n = raw as? NSNumber {
            port = n.intValue
        } else if let s = raw as? String, let parsed = Int(s) {
            port = parsed
        } else {
            return nil
        }
        return (1...65535).contains(port) ? port : nil
    }

    private static func formatProxyURL(scheme: String, host: String, port: Int) -> String {
        if host.contains(":"), !host.hasPrefix("[") {
            return "\(scheme)://[\(host)]:\(port)"
        }
        return "\(scheme)://\(host):\(port)"
    }
}

private struct ProxySyncLifecycleModifier: ViewModifier {
    let environment: AppEnvironment
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: environment.isEngineReady, initial: true) { _, isReady in
                guard isReady else { return }
                triggerSync()
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active, environment.isEngineReady else { return }
                triggerSync()
            }
    }

    private func triggerSync() {
        let prefsStore = environment.core.preferencesStore
        let pythonRuntime = environment.core.pythonRuntime
        let panEngine = environment.panEngine
        Task.detached(priority: .utility) {
            await ProxySyncService.sync(
                preferencesStore: prefsStore,
                pythonRuntime: pythonRuntime,
                panEngine: panEngine
            )
        }
    }
}

extension View {
    func syncProxyLifecycle(environment: AppEnvironment) -> some View {
        modifier(ProxySyncLifecycleModifier(environment: environment))
    }
}
