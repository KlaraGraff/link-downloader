import Foundation

/// Concrete `CoreUpdateService` bridging online yt-dlp core checks/updates and app version checks
/// to embedded Python (`ios_bridge.py` → `android_bridge.py`).
public final class PythonCoreUpdateService: CoreUpdateService, @unchecked Sendable {
    private let runtime: any PythonRuntime
    private let hostServices: HostServicesImpl?

    public init(runtime: any PythonRuntime, hostServices: HostServicesImpl? = nil) {
        self.runtime = runtime
        self.hostServices = hostServices
    }

    public func info() async -> CoreUpdateInfo {
        guard let raw = try? await runtime.call(function: PythonBridgeFunction.coreInfo, argsJSON: "{}"),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.coreInfo) else {
            return CoreUpdateInfo(currentVersion: "", bundledVersion: "")
        }
        let err = (dict["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return CoreUpdateInfo(
            currentVersion: (dict["version"] as? String) ?? "",
            bundledVersion: (dict["bundled"] as? String) ?? "",
            downloadedVersion: (dict["downloaded"] as? String) ?? "",
            isOverrideActive: PythonBridgeJSON.boolValue(dict["active"]) ?? false,
            overrideError: err
        )
    }

    public func checkLatest(channel: CoreUpdateChannel) async throws -> CoreLatestCheck {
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
        let raw = try await runtime.call(function: PythonBridgeFunction.coreReset, argsJSON: "{}")
        _ = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.coreReset)
    }

    public func checkAppUpdate(currentVersion: String) async throws -> AppReleaseInfo {
        let args = try PythonBridgeJSON.encode(["current": currentVersion])
        let raw = try await runtime.call(function: PythonBridgeFunction.appCheck, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.appCheck)
        if let ok = PythonBridgeJSON.boolValue(dict["ok"]), !ok {
            let err = (dict["error"] as? String) ?? "检查新版本失败"
            throw PythonBridgeError.remoteError(code: "app_check", message: err)
        }
        let version = (dict["version"] as? String) ?? ""
        let pageRaw = (dict["page"] as? String) ?? ""
        return AppReleaseInfo(
            version: version,
            pageURL: pageRaw.isEmpty ? nil : URL(string: pageRaw),
            notes: (dict["notes"] as? String) ?? "",
            publishedAt: (dict["published"] as? String) ?? ""
        )
    }
}
