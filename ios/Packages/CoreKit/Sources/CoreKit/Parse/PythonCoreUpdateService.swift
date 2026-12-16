import Foundation

/// Concrete `CoreUpdateService` bridging online yt-dlp core checks/updates and app version checks
/// to embedded Python (`ios_bridge.py` → `android_bridge.py`).
///
/// In `testflight` builds (`LD_DISTRIBUTION_TESTFLIGHT` / `allowsOnlineCoreUpdate == false`),
/// online parser-core updates are disabled at compile time to comply with App Review 2.5.2
/// while bundled `yt-dlp` continues to operate normally.
public final class PythonCoreUpdateService: CoreUpdateService, @unchecked Sendable {
    public static let onlineUpdateDisabledCode = "core_update_disabled"
    public static let onlineUpdateDisabledMessage = "当前分发版本已禁用解析内核在线更新，请使用 App 内置解析内核"

    private let runtime: any PythonRuntime
    private let hostServices: HostServicesImpl?
    public let allowsOnlineCoreUpdate: Bool

    public init(
        runtime: any PythonRuntime,
        hostServices: HostServicesImpl? = nil,
        allowsOnlineCoreUpdate: Bool = DistributionVariant.current.allowsOnlineCoreUpdate
    ) {
        self.runtime = runtime
        self.hostServices = hostServices
        self.allowsOnlineCoreUpdate = allowsOnlineCoreUpdate
    }

    public func info() async -> CoreUpdateInfo {
        guard let raw = try? await runtime.call(function: PythonBridgeFunction.coreInfo, argsJSON: "{}"),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.coreInfo) else {
            return CoreUpdateInfo(currentVersion: "", bundledVersion: "")
        }
        let bundled = (dict["bundled"] as? String) ?? ""
        let current = (dict["version"] as? String) ?? ""
        guard allowsOnlineCoreUpdate else {
            let effective = bundled.isEmpty ? current : bundled
            return CoreUpdateInfo(
                currentVersion: effective,
                bundledVersion: effective,
                downloadedVersion: "",
                isOverrideActive: false,
                overrideError: nil
            )
        }
        let err = (dict["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return CoreUpdateInfo(
            currentVersion: current,
            bundledVersion: bundled,
            downloadedVersion: (dict["downloaded"] as? String) ?? "",
            isOverrideActive: PythonBridgeJSON.boolValue(dict["active"]) ?? false,
            overrideError: err
        )
    }

    public func checkLatest(channel: CoreUpdateChannel) async throws -> CoreLatestCheck {
        try requireOnlineCoreUpdateEnabled()
        let args = try PythonBridgeJSON.encode(["channel": channel.rawValue])
        let raw = try await runtime.call(function: PythonBridgeFunction.coreLatest, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.coreLatest)
        if let ok = PythonBridgeJSON.boolValue(dict["ok"]), !ok {
            let err = (dict["error"] as? String) ?? "检查内核更新失败"
            throw PythonBridgeError.remoteError(code: "core_latest", message: err)
        }
        return CoreLatestCheck(
            latestVersion: (dict["latest"] as? String) ?? "",
            hasUpdate: PythonBridgeJSON.boolValue(dict["newer"]) ?? false,
            isUpToDate: PythonBridgeJSON.boolValue(dict["uptodate"]) ?? false
        )
    }

    public func installUpdate(
        channel: CoreUpdateChannel,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> CoreUpdateResult {
        try requireOnlineCoreUpdateEnabled()
        hostServices?.registerCoreUpdateProgressHandler(onProgress)
        defer { hostServices?.clearCoreUpdateProgressHandler() }

        let args = try PythonBridgeJSON.encode(["channel": channel.rawValue])
        let raw = try await runtime.call(function: PythonBridgeFunction.coreUpdate, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.coreUpdate)
        if let ok = PythonBridgeJSON.boolValue(dict["ok"]), !ok {
            let err = (dict["error"] as? String) ?? "内核更新失败"
            throw PythonBridgeError.remoteError(code: "core_update", message: err)
        }
        return CoreUpdateResult(
            oldVersion: (dict["old"] as? String) ?? "",
            newVersion: (dict["new"] as? String) ?? "",
            updated: PythonBridgeJSON.boolValue(dict["updated"]) ?? false,
            pendingRestart: PythonBridgeJSON.boolValue(dict["pending"]) ?? false
        )
    }

    public func resetOverride() async throws {
        try requireOnlineCoreUpdateEnabled()
        let raw = try await runtime.call(function: PythonBridgeFunction.coreReset, argsJSON: "{}")
        _ = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.coreReset)
    }

    private func requireOnlineCoreUpdateEnabled() throws {
        guard allowsOnlineCoreUpdate else {
            throw PythonBridgeError.remoteError(
                code: Self.onlineUpdateDisabledCode,
                message: Self.onlineUpdateDisabledMessage
            )
        }
    }

    public func checkAppUpdate(currentVersion: String, buildVersion: String? = nil) async throws -> AppReleaseInfo {
        var payload: [String: Any] = ["current": currentVersion]
        if let build = buildVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !build.isEmpty {
            payload["build"] = build
        }
        let args = try PythonBridgeJSON.encode(payload)
        let raw = try await runtime.call(function: PythonBridgeFunction.appCheck, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.appCheck)
        if let ok = PythonBridgeJSON.boolValue(dict["ok"]), !ok {
            let err = (dict["error"] as? String) ?? "检查新版本失败"
            throw PythonBridgeError.remoteError(code: "app_check", message: err)
        }
        let version = (dict["version"] as? String) ?? ""
        let pageRaw = (dict["page"] as? String) ?? ""
        let sections = Self.decodeSections(dict["sections"])
        return AppReleaseInfo(
            version: version,
            pageURL: pageRaw.isEmpty ? nil : URL(string: pageRaw),
            notes: (dict["notes"] as? String) ?? "",
            sections: sections,
            publishedAt: (dict["published"] as? String) ?? ""
        )
    }

    static func decodeSections(_ raw: Any?) -> [AppReleaseNoteSection] {
        guard let entries = raw as? [[String: Any]] else { return [] }
        return entries.compactMap { entry in
            let title = ((entry["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawItems = (entry["items"] as? [Any]) ?? []
            let items = rawItems
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !items.isEmpty else { return nil }
            return AppReleaseNoteSection(title: title, items: items)
        }
    }
}
