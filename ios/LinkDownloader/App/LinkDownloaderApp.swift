import CoreKit
import PanKit
import SwiftUI

enum AppLaunchMode: Sendable {
    case live, testHost, uiTest

    // Distribution binaries never inspect process markers or look up XCTest classes.
    #if DEBUG
    static let current = resolve(
        allowsTesting: true,
        arguments: ProcessInfo.processInfo.arguments,
        environment: ProcessInfo.processInfo.environment,
        hasXCTestCase: NSClassFromString("XCTestCase") != nil
    )
    #else
    static let current = AppLaunchMode.live
    #endif

    static func resolve(
        allowsTesting: Bool,
        arguments: [String],
        environment: [String: String],
        hasXCTestCase: Bool
    ) -> Self {
        guard allowsTesting else { return .live }
        if arguments.contains("-LD_UITEST_ISOLATED") { return .uiTest }
        if environment["XCTestConfigurationFilePath"] != nil || hasXCTestCase { return .testHost }
        return .live
    }
}

@main
struct LinkDownloaderApp: App {
    static var isUITestIsolated: Bool { AppLaunchMode.current == .uiTest }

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
            fatalError("Refusing to start UI tests outside isolated temporary storage")
        }
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        var tasks = [DownloadTaskRecord(id: "uitest-task-1", title: "示例已完成视频", platform: "B站", optionLabel: "1080P 高清", status: .done, downloadedBytes: 38_400_000, totalBytes: 38_400_000)]
        if ProcessInfo.processInfo.arguments.contains("-LD_UITEST_UNCERTAIN_PHOTOS") {
            tasks = [DownloadTaskRecord(id: "pending", title: "相册测试", platform: "B站", optionLabel: "720P",
                                        status: .failed, errorMessage: MediaSaverError.photoCommitUncertain.localizedDescription)]
        }
        // `-LD_UITEST_DOWNLOADED_VIDEO <path>`: every parsed link was downloaded before, as this local file.
        let args = ProcessInfo.processInfo.arguments
        var hits: [HistoryHit] = []
        if let flag = args.firstIndex(of: "-LD_UITEST_DOWNLOADED_VIDEO"), flag + 1 < args.count {
            hits = [HistoryHit(quality: "1080P", uri: URL(fileURLWithPath: args[flag + 1]).absoluteString, timestamp: 1)]
        }
        let p = CoreServices.populatedPreview
        let core = CoreServices(
            paths: .temporary(root: dataDir), pythonRuntime: p.pythonRuntime, parseService: FakeParseService(historyHits: hits),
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

    static func makeRouter(
        mode: AppLaunchMode = .current,
        suiteName: String = "io.github.klaragraff.linkdownloader.testhost.router.\(UUID().uuidString)"
    ) -> AppRouter {
        if mode == .live {
            return AppRouter(userDefaults: .standard, restorePersistedDestination: true)
        }
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("Refusing to run tests with standard router defaults")
        }
        return AppRouter(
            userDefaults: defaults,
            restorePersistedDestination: false,
            torrentCachesDirectory: AppEnvironment.sharedLive.core.paths.caches
        )
    }

    @State private var router = LinkDownloaderApp.makeRouter()
    @State private var environment = AppEnvironment.sharedLive

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(router)
                .environment(environment)
                .syncProxyLifecycle(environment: environment)
                .alert(
                    "下载任务列表有问题",
                    isPresented: Binding(
                        get: { environment.taskListProblem != nil },
                        set: { if !$0 { environment.dismissTaskListProblem() } }
                    ),
                    presenting: environment.taskListProblem
                ) { _ in
                    Button("好", role: .cancel) {}
                } message: { problem in
                    switch problem {
                    case .damagedFileKept:
                        Text("任务列表文件已损坏，部分或全部任务可能已丢失。原文件已保留。已保存的视频和下载记录不受影响。")
                    case .unavailable:
                        Text("暂时打不开任务列表，以前的任务没有显示。请检查存储空间，然后重新打开 App。")
                    }
                }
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
