import CoreKit
import Foundation
import Observation

/// ViewModel contract for `SettingsView` (owned and completed by WO-07).
@Observable
@MainActor
final class SettingsViewModel {
    private let pythonRuntime: any PythonRuntime
    private let coreUpdateService: any CoreUpdateService
    private let netGuard: any NetGuard
    private let preferencesStore: any PreferencesStore

    var preferences: AppPreferences = AppPreferences()
    var diagnostics: RuntimeDiagnostics?
    var coreInfo: CoreUpdateInfo?
    var latestCoreCheck: CoreLatestCheck?
    var coreUpdateProgress: Double?
    var latestAppRelease: AppReleaseInfo?
    var isRunningSelfCheck: Bool = false
    var isUpdatingCore: Bool = false
    var statusMessage: String?
    var errorMessage: String?

    init(
        pythonRuntime: any PythonRuntime = FakePythonRuntime(),
        coreUpdateService: any CoreUpdateService = FakeCoreUpdateService(),
        netGuard: any NetGuard = FakeNetGuard(),
        preferencesStore: any PreferencesStore = FakePreferencesStore()
    ) {
        self.pythonRuntime = pythonRuntime
        self.coreUpdateService = coreUpdateService
        self.netGuard = netGuard
        self.preferencesStore = preferencesStore
    }

    func load() async {
        preferences = await preferencesStore.load()
        diagnostics = await pythonRuntime.diagnostics()
        coreInfo = await coreUpdateService.info()
    }

    func savePreferences() async {
        await preferencesStore.save(preferences)
        await netGuard.setPolicy(preferences.meteredPolicy)
        await pythonRuntime.applyPreferences(preferences)
    }

    func runRuntimeSelfCheck() async {
        isRunningSelfCheck = true
        defer { isRunningSelfCheck = false }
        do {
            try await pythonRuntime.start()
            diagnostics = try await pythonRuntime.preload()
            coreInfo = await coreUpdateService.info()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func checkLatestCore(channel: CoreUpdateChannel = .stable) async {
        do {
            latestCoreCheck = try await coreUpdateService.checkLatest(channel: channel)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func installCoreUpdate(channel: CoreUpdateChannel = .stable) async {
        isUpdatingCore = true
        coreUpdateProgress = 0
        defer {
            isUpdatingCore = false
            coreUpdateProgress = nil
        }
        do {
            let result = try await coreUpdateService.installUpdate(channel: channel) { [weak self] progress in
                Task { @MainActor in self?.coreUpdateProgress = progress }
            }
            coreInfo = await coreUpdateService.info()
            statusMessage = result.pendingRestart ? "已下载新内核 \(result.newVersion)，重启 App 后生效" : "当前已是最新内核"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func resetCoreOverride() async {
        do {
            try await coreUpdateService.resetOverride()
            coreInfo = await coreUpdateService.info()
            statusMessage = "已恢复内置解析内核，重启 App 后生效"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func checkAppUpdate(currentVersion: String) async {
        do {
            latestAppRelease = try await coreUpdateService.checkAppUpdate(currentVersion: currentVersion)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
