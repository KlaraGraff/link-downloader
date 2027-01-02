import CoreKit
import Foundation
import Observation
import PanKit
import UIKit

/// ViewModel contract for `SettingsView` (owned and completed by WO-07).
@Observable
@MainActor
final class SettingsViewModel {
    private let pythonRuntime: any PythonRuntime
    private let coreUpdateService: any CoreUpdateService
    private let netGuard: any NetGuard
    private let preferencesStore: any PreferencesStore
    private let panEngine: (any PanEngine)?
    let avatarDirectoryURL: URL
    let distribution: DistributionVariant

    var allowsOnlineCoreUpdate: Bool { distribution.allowsOnlineCoreUpdate }
    var allowsSideloadAppUpdateCheck: Bool { distribution.allowsSideloadAppUpdateCheck }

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
    var proxyErrorMessage: String?

    // Extended UI state for channels, avatar, and version checks.
    var selectedCoreChannel: CoreUpdateChannel = .stable
    var isCheckingCore: Bool = false
    var isCheckingAppUpdate: Bool = false
    var isProcessingAvatar: Bool = false
    var avatarImageData: Data?
    var avatarImage: UIImage?

    init(
        pythonRuntime: any PythonRuntime = FakePythonRuntime(),
        coreUpdateService: any CoreUpdateService = FakeCoreUpdateService(),
        netGuard: any NetGuard = FakeNetGuard(),
        preferencesStore: any PreferencesStore = FakePreferencesStore(),
        panEngine: (any PanEngine)? = nil,
        avatarDirectoryURL: URL? = nil,
        distribution: DistributionVariant = AppEnvironment.distribution
    ) {
        self.pythonRuntime = pythonRuntime
        self.coreUpdateService = coreUpdateService
        self.netGuard = netGuard
        self.preferencesStore = preferencesStore
        self.panEngine = panEngine
        self.avatarDirectoryURL = avatarDirectoryURL
            ?? StoragePaths.live().applicationSupport.appendingPathComponent("avatar", isDirectory: true)
        self.distribution = distribution
    }

    func load() async {
        preferences = await preferencesStore.load()
        if let store = preferencesStore as? UserDefaultsPreferencesStore, store.consumeProxyResetNotice() {
            proxyErrorMessage = String(localized: "Proxy cleared. Enter an address without credentials.", table: "Proxy")
        }
        diagnostics = await pythonRuntime.diagnostics()
        coreInfo = await coreUpdateService.info()
        await loadAvatarIfPresent()
    }

    /// The same choices as `KEEP_PARSED` and `MAX_PARSE_GAP` in app/config.py.
    static let keepParsedChoices = [0, 5, 60, 1440, 4320, 10080]
    static func keepParsedLabel(_ minutes: Int) -> String {
        switch minutes {
        case 0: return "不留"
        case ..<60: return "\(minutes) 分钟"
        case ..<1440: return "\(minutes / 60) 小时"
        default: return "\(minutes / 1440) 天" + (minutes == 1440 ? "（默认）" : "")
        }
    }
    static let maxParseGapSeconds = 30

    /// Saved as nil while the old names are used, so nothing changes for downloads.
    var fileNaming: FileNaming {
        get { FileNaming(encoded: preferences.fileNaming) }
        set { preferences.fileNaming = newValue.isLegacy ? nil : newValue.encoded }
    }

    var isClearingParsedResults = false

    func clearParsedResults() async {
        guard !isClearingParsedResults else { return }
        isClearingParsedResults = true
        defer { isClearingParsedResults = false }
        do {
            let raw = try await pythonRuntime.call(function: PythonBridgeFunction.forgetParsed, argsJSON: "{}")
            let answer = try JSONDecoder().decode(PythonBridgeEnvelope<String>.self, from: Data(raw.utf8))
            statusMessage = answer.ok ? "✓ 已清空普通解析缓存。收藏夹缓存和首页卡片保留" : "没有清空成，请检查剩余空间后重试"
        } catch {
            statusMessage = "没有清空成，请检查剩余空间后重试"
        }
    }

    func savePreferences() async {
        preferences.connectionsPerFile = min(max(preferences.connectionsPerFile, 1), 32)
        preferences.maxConcurrentDownloads = min(max(preferences.maxConcurrentDownloads, 1), 3)
        await preferencesStore.save(preferences)
        await netGuard.setPolicy(preferences.meteredPolicy)
        await pythonRuntime.applyPreferences(preferences)
    }

    @discardableResult
    func saveProxy(
        _ rawProxy: String,
        systemProxyProvider: @escaping @Sendable () -> String = ProxySyncService.readSystemProxy
    ) async -> Bool {
        if let validationError = ProxySyncService.validateManualProxy(rawProxy) {
            proxyErrorMessage = validationError
            return false
        }
        proxyErrorMessage = nil
        let normalized = ProxySyncService.normalizeManualProxy(rawProxy)
        preferences.proxyURL = normalized
        await savePreferences()
        await ProxySyncService.sync(
            manualProxy: normalized,
            preferencesStore: preferencesStore,
            pythonRuntime: pythonRuntime,
            panEngine: panEngine,
            systemProxyProvider: systemProxyProvider
        )
        statusMessage = normalized.isEmpty ? "已恢复跟随系统代理" : "代理已保存并立即生效"
        return true
    }

    func runRuntimeSelfCheck() async {
        isRunningSelfCheck = true
        defer { isRunningSelfCheck = false }
        do {
            try await pythonRuntime.start()
            diagnostics = try await pythonRuntime.preload()
            coreInfo = await coreUpdateService.info()
            statusMessage = "内核自检完成"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func checkLatestCore(channel: CoreUpdateChannel = .stable) async {
        isCheckingCore = true
        defer { isCheckingCore = false }
        do {
            let check = try await coreUpdateService.checkLatest(channel: channel)
            latestCoreCheck = check
            if check.hasUpdate {
                statusMessage = "发现新解析内核版本 \(check.latestVersion)（\(channel.displayName)）"
            } else {
                statusMessage = "解析内核已是最新（\(check.latestVersion)）"
            }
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
            latestCoreCheck = CoreLatestCheck(
                latestVersion: result.newVersion,
                hasUpdate: false,
                isUpToDate: true
            )
            statusMessage = result.pendingRestart
                ? "已下载新内核 \(result.newVersion)，重启 App 后生效"
                : "当前已是最新内核"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func resetCoreOverride() async {
        do {
            try await coreUpdateService.resetOverride()
            coreInfo = await coreUpdateService.info()
            latestCoreCheck = nil
            statusMessage = "已恢复内置解析内核，重启 App 后生效"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func checkAppUpdate(currentVersion: String, buildVersion: String? = nil) async {
        isCheckingAppUpdate = true
        defer { isCheckingAppUpdate = false }
        do {
            let release = try await coreUpdateService.checkAppUpdate(
                currentVersion: currentVersion,
                buildVersion: buildVersion
            )
            latestAppRelease = release
            if release.hasNewVersion {
                let nextDisplay = AppVersionFormatter.displayVersion(release.version)
                statusMessage = "发现新版本 \(nextDisplay)，可通过发布页或 AltStore / SideStore 源更新"
            } else {
                let currentDisplay = AppVersionFormatter.displayVersion(
                    shortVersion: currentVersion,
                    buildVersion: buildVersion
                )
                statusMessage = "当前 App（\(currentDisplay)）已是最新版本"
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Avatar Cropping & Persistence (Off Main Thread)

    func loadAvatarIfPresent() async {
        guard let filename = preferences.avatarFilename, !filename.isEmpty else {
            avatarImageData = nil
            avatarImage = nil
            return
        }
        let fileURL = avatarDirectoryURL.appendingPathComponent(filename)
        let loaded: (Data?, UIImage?) = await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: fileURL) else { return (nil, nil) }
            let decoded = UIImage(data: data)
            return (data, decoded?.preparingForDisplay() ?? decoded)
        }.value
        avatarImageData = loaded.0
        avatarImage = loaded.1
    }

    func saveAvatar(from rawImageData: Data, targetSize: Int = 512) async {
        isProcessingAvatar = true
        defer { isProcessingAvatar = false }

        let dirURL = avatarDirectoryURL
        let result: Result<(String, Data, UIImage?), Error> = await Task.detached(priority: .userInitiated) {
            guard let pngData = Self.cropSquareAvatarPNGData(from: rawImageData, targetSize: targetSize) else {
                return .failure(NSError(
                    domain: "LinkDownloader.Avatar",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "无法读取或裁剪所选图片"]
                ))
            }
            do {
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                let filename = "avatar.png"
                let destination = dirURL.appendingPathComponent(filename)
                try pngData.write(to: destination, options: [.atomic])
                let decoded = UIImage(data: pngData)
                let prepared = decoded?.preparingForDisplay() ?? decoded
                return .success((filename, pngData, prepared))
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let (filename, pngData, preparedImage)):
            avatarImageData = pngData
            avatarImage = preparedImage
            preferences.avatarFilename = filename
            await savePreferences()
            statusMessage = "头像已更新"
            errorMessage = nil
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    func removeAvatar() async {
        let filename = preferences.avatarFilename
        let dirURL = avatarDirectoryURL
        await Task.detached(priority: .utility) {
            if let filename, !filename.isEmpty {
                let fileURL = dirURL.appendingPathComponent(filename)
                try? FileManager.default.removeItem(at: fileURL)
            }
        }.value
        avatarImageData = nil
        avatarImage = nil
        preferences.avatarFilename = nil
        await savePreferences()
        statusMessage = "已恢复默认头像"
    }

    /// Center-crops any supported image data to a square `targetSize x targetSize` PNG off the main thread.
    nonisolated static func cropSquareAvatarPNGData(from rawData: Data, targetSize: Int = 512) -> Data? {
        guard let sourceImage = UIImage(data: rawData) else { return nil }
        let width = sourceImage.size.width
        let height = sourceImage.size.height
        guard width >= 8, height >= 8 else { return nil }

        let side = CGFloat(max(64, targetSize))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let cropped = renderer.image { _ in
            let scale = max(side / width, side / height)
            let scaledW = width * scale
            let scaledH = height * scale
            let drawRect = CGRect(
                x: (side - scaledW) / 2.0,
                y: (side - scaledH) / 2.0,
                width: scaledW,
                height: scaledH
            )
            sourceImage.draw(in: drawRect)
        }
        return cropped.pngData()
    }
}
