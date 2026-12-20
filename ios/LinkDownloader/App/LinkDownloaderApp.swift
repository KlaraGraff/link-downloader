import CoreKit
import PanKit
import SwiftUI

@main
struct LinkDownloaderApp: App {
    static let uiTestIsolatedArgument = "-LD_UITEST_ISOLATED"
    static var isUITestIsolated: Bool { ProcessInfo.processInfo.arguments.contains(uiTestIsolatedArgument) }

    static func resolveUITestDataDirectory(
        overridePath: String? = ProcessInfo.processInfo.environment["LD_UITEST_DATA_DIR"],
        tempRoot: URL = FileManager.default.temporaryDirectory
    ) -> URL? {
        let base = tempRoot.resolvingSymlinksInPath().standardizedFileURL
        let raw = overridePath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? base.appendingPathComponent("ld-uitest-\(UUID().uuidString)", isDirectory: true)
        let dir = raw.resolvingSymlinksInPath().standardizedFileURL
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        return (dir.path == base.path || dir.path.hasPrefix(prefix)) ? dir : nil
    }

    @MainActor
    static func makeUITestIsolatedEnvironment(overridePath: String? = ProcessInfo.processInfo.environment["LD_UITEST_DATA_DIR"]) -> AppEnvironment {
        let suite = "io.github.klaragraff.linkdownloader.uitest.\(UUID().uuidString)"
        guard let dataDir = resolveUITestDataDirectory(overridePath: overridePath),
              let defaults = UserDefaults(suiteName: suite),
              let prefs = UserDefaultsPreferencesStore(suiteName: suite) else {
            fatalError("Refusing to start \(uiTestIsolatedArgument) outside isolated temporary storage")
        }
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        var tasks = [DownloadTaskRecord(id: "uitest-task-1", title: "示例已完成视频", platform: "B站", optionLabel: "1080P 高清", status: .done, downloadedBytes: 38_400_000, totalBytes: 38_400_000)]
        if ProcessInfo.processInfo.arguments.contains("-LD_UITEST_UNCERTAIN_PHOTOS") {
            tasks = [DownloadTaskRecord(id: "pending", title: "相册测试", platform: "B站", optionLabel: "720P",
                                        status: .failed, errorMessage: MediaSaverError.photoCommitUncertain.localizedDescription)]
        }
        let p = CoreServices.populatedPreview
        let core = CoreServices(
            paths: .temporary(root: dataDir), pythonRuntime: p.pythonRuntime, parseService: p.parseService,
            downloadStore: FakeDownloadStore(initialTasks: tasks), downloadQueue: FakeDownloadQueue(initialTasks: tasks),
            progressStore: p.progressStore, backgroundTransfer: p.backgroundTransfer, netGuard: p.netGuard,
            mediaSaver: p.mediaSaver, library: p.library, hostServices: p.hostServices, authService: p.authService,
            coreUpdateService: p.coreUpdateService, helpService: p.helpService, preferencesStore: prefs
        )
        let pan = FakePanEngine(initialTasks: [PanTask(id: "uitest-pan-1", provider: .quark, name: "示例 1080P 视频", status: .running, downloadedBytes: 12_800_000, totalBytes: 38_400_000)])
        Task { _ = try? await pan.tgSignIn(code: "uitest") }
        return AppEnvironment(core: core, panEngine: pan, media: .preview, isPanEngineLive: false, initiallyReady: true, keychainStore: .inMemory(), notifier: NoopNotifier(), onboardingDefaults: defaults, suppressOnboarding: true)
    }

    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    @State private var router: AppRouter = {
        if Self.isUITestIsolated || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            let suiteName = "io.github.klaragraff.linkdownloader.testhost.router.\(UUID().uuidString)"
            let tempCaches = Self.isUITestIsolated
                ? AppEnvironment.sharedLive.core.paths.caches
                : FileManager.default.temporaryDirectory.appendingPathComponent("ld-testhost-caches-\(UUID().uuidString)", isDirectory: true)
            return AppRouter(
                userDefaults: UserDefaults(suiteName: suiteName),
                restorePersistedDestination: false,
                torrentCachesDirectory: tempCaches
            )
        }
        return AppRouter(
            userDefaults: .standard,
            restorePersistedDestination: true
        )
    }()
    @State private var environment = AppEnvironment.sharedLive

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(router)
                .environment(environment)
                .syncProxyLifecycle(environment: environment)
                .onOpenURL { url in
                    router.handleIncomingURL(url)
                }
                .onAppear {
                    appDelegate.backgroundTransfer = environment.core.backgroundTransfer
                    appDelegate.appEnvironment = environment
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .background:
                        environment.handleDidEnterBackground()
                    case .active:
                        environment.handleDidBecomeActive()
                    case .inactive:
                        break
                    @unknown default:
                        break
                    }
                }
        }
    }
}
