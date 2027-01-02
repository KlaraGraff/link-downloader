import CoreKit
import PanKit
import QuickLook
import SwiftUI
import UIKit
import os

/// Row background resolution for `SidebarMenuView`.
/// Every row in the compact drawer (including the modal `设置` button) must set an explicit
/// `.listRowBackground` so `.listStyle(.sidebar)` never falls back to an opaque white cell fill.
/// In the iPad split view only the row of the page on screen gets a fill; the others keep the system background.
enum SidebarCompactRowBackground: Equatable {
    case selected
    case clear
    case systemDefault

    static func resolve(
        destination: AppDestination,
        selectedDestination: AppDestination,
        isCompactDrawer: Bool
    ) -> Self {
        guard isCompactDrawer else {
            return selectedDestination == destination ? .selected : .systemDefault
        }
        // Settings opens as a modal sheet rather than a persistent sidebar selection.
        if destination == .settings {
            return .clear
        }
        return selectedDestination == destination ? .selected : .clear
    }
}

/// Presentation style contract for root-level modals and scrollable sheets (N11, N12, N13).
enum RootModalDetent: Hashable, Sendable {
    case medium
    case large

    var presentationDetent: PresentationDetent {
        switch self {
        case .medium: return .medium
        case .large: return .large
        }
    }
}

enum RootModalPresentationStyle: Equatable, Sendable {
    case fullScreenCover
    case sheet(detents: Set<RootModalDetent>, scrollsContent: Bool)
}

enum RootModalPresentation {
    static let loginDetents: Set<RootModalDetent> = [.large]
    static let helpTourDetents: Set<RootModalDetent> = [.medium, .large]

    static func presentationDetents(for detents: Set<RootModalDetent>) -> Set<PresentationDetent> {
        Set(detents.map(\.presentationDetent))
    }

    static func style(for sheet: AppSheet) -> RootModalPresentationStyle {
        switch sheet {
        case .login:
            return .sheet(detents: loginDetents, scrollsContent: false)
        case .qrScanner:
            return .fullScreenCover
        }
    }

    static var mediaPlayerStyle: RootModalPresentationStyle {
        .fullScreenCover
    }

    static var helpTourStyle: RootModalPresentationStyle {
        .sheet(detents: helpTourDetents, scrollsContent: true)
    }

    @MainActor
    static func isLoginSheetPresented(for router: AppRouter) -> Bool {
        router.activeSheet == .login
    }

    @MainActor
    static func isQRScannerPresented(for router: AppRouter) -> Bool {
        router.activeSheet == .qrScanner
    }
}

/// Root-level presentation state for recent downloads opened from the sidebar (N9).
/// Owned by `RootView` above `SidebarContainer` so closing the drawer — including under
/// Reduce Motion — never drops a pending full-screen player or QuickLook presentation.
@Observable
@MainActor
final class RootMediaPresenter {
    static let playableExtensions: Set<String> = ["mp4", "mov", "m4v", "m4a", "mp3", "aac", "wav"]

    var playerTarget: MediaPlayerTarget?
    var quickLookURL: URL?
    private var resolutionTask: Task<Void, Never>?

    @discardableResult
    func openRecentDownload(
        _ item: HistoryItem,
        isCompactDrawer: Bool,
        reduceMotion: Bool,
        router: AppRouter,
        resolveAsset: @escaping @Sendable (String) async -> ResolvedMediaAsset
    ) -> Task<Void, Never>? {
        if isCompactDrawer {
            withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                router.isSidebarOpen = false
            }
        }
        guard !item.savedURI.isEmpty else {
            router.navigate(to: .library(sectionID: item.sectionID))
            return nil
        }
        resolutionTask?.cancel()
        let task = Task { [weak self] in
            let asset = await resolveAsset(item.savedURI)
            guard !Task.isCancelled, let self else { return }
            self.applyResolvedAsset(asset, for: item, router: router)
        }
        resolutionTask = task
        return task
    }

    func applyResolvedAsset(
        _ asset: ResolvedMediaAsset,
        for item: HistoryItem,
        router: AppRouter
    ) {
        switch asset {
        case .photoLibrary(let localID):
            quickLookURL = nil
            playerTarget = MediaPlayerTarget(
                title: item.title,
                source: .photoLibrary(localIdentifier: localID),
                history: item
            )
        case .localFile(let url):
            if Self.playableExtensions.contains(url.pathExtension.lowercased()) {
                quickLookURL = nil
                playerTarget = MediaPlayerTarget(
                    title: item.title,
                    source: .localFile(url),
                    history: item
                )
            } else {
                playerTarget = nil
                quickLookURL = url
            }
        case .missing:
            router.navigate(to: .library(sectionID: item.sectionID))
            router.showToast("原文件不存在或已被移动，已定位到历史记录")
        }
    }
}

/// Adaptive root navigation shell:
/// - Regular width (iPad): native `NavigationSplitView`.
/// - Compact width (iPhone): Claude-style thin `SidebarContainer` wrapping native `NavigationStack` screens.
struct RootView: View {
    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var splitVisibility: NavigationSplitViewVisibility = .automatic
    @State private var loggedFirstFrame = false
    @State private var homeViewModel = HomeViewModel()
    @State private var panViewModel: PanViewModel?
    @State private var telegramViewModel: TelegramViewModel?
    @State private var mediaPresenter = RootMediaPresenter()

    private static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "Startup")

    private var activePalette: Palette {
        let effectiveScheme = env.themeMode.colorScheme ?? systemColorScheme
        return Palette.resolve(colorScheme: effectiveScheme, oledDark: env.oledDark)
    }

    var body: some View {
        @Bindable var bindableRouter = router
        @Bindable var bindableEnv = env

        Group {
            if horizontalSizeClass == .regular {
                NavigationSplitView(columnVisibility: $splitVisibility) {
                    SidebarMenuView(isCompactDrawer: false) { item in
                        openRecentDownload(item, isCompactDrawer: false)
                    }
                } detail: {
                    mainNavigationStack(showsMenuButton: false)
                }
            } else {
                SidebarContainer(
                    isOpen: $bindableRouter.isSidebarOpen,
                    edgeDragEnabled: router.isSidebarEdgeDragEnabled
                ) {
                    SidebarMenuView(isCompactDrawer: true) { item in
                        openRecentDownload(item, isCompactDrawer: true)
                    }
                } content: {
                    mainNavigationStack(showsMenuButton: true)
                }
            }
        }
        .overlay {
            ToastOverlay(
                message: router.toastMessage,
                bottomPadding: router.path.isEmpty ? 124 : 28
            )
        }
        .sheet(isPresented: $bindableRouter.isSettingsSheetPresented) {
            SettingsSheetContainer()
                .environment(router)
                .environment(env)
                .environment(\.palette, activePalette)
                .preferredColorScheme(env.themeMode.colorScheme)
                .tint(activePalette.accent)
        }
        .sheet(isPresented: loginSheetBinding) {
            LoginView()
                .environment(router)
                .environment(env)
                .environment(\.palette, activePalette)
                .preferredColorScheme(env.themeMode.colorScheme)
                .tint(activePalette.accent)
                .presentationDetents(RootModalPresentation.presentationDetents(for: RootModalPresentation.loginDetents))
                .presentationDragIndicator(.visible)
        }
        .fullScreenCover(isPresented: qrScannerCoverBinding) {
            QRScannerView()
                .environment(router)
                .environment(env)
                .environment(\.palette, activePalette)
                .preferredColorScheme(env.themeMode.colorScheme)
                .tint(activePalette.accent)
        }
        .sheet(item: Binding(
            get: { env.activeCaptcha },
            set: { newValue in
                if newValue == nil, let dismissed = env.activeCaptcha {
                    env.activeCaptcha = nil
                    Task { _ = try? await env.cancelCaptcha(id: dismissed.id) }
                }
            }
        )) { challenge in
            PanCaptchaSheet(
                challenge: env.activeCaptcha ?? challenge,
                isRefreshing: env.isRefreshingCaptcha,
                onSubmit: { code in try await env.submitCaptcha(code: code) },
                onRefresh: { try await env.refreshCaptcha() },
                onCancel: { try await env.cancelCaptcha() }
            )
        }
        .meteredNetworkAlert(
            isPresented: Binding(
                get: { env.isMeteredPromptPresented },
                set: { env.isMeteredPromptPresented = $0 }
            ),
            pausedCount: env.meteredPausedCount,
            remainingBytes: env.meteredRemainingBytes,
            onAllowCellular: {
                Task {
                    await env.allowCellularAndResumeAll()
                    router.showToast("已允许使用移动数据继续下载")
                }
            },
            onWaitForWiFi: {
                Task {
                    await env.waitForWiFi()
                    router.showToast("将等待连接 Wi-Fi 后自动继续")
                }
            }
        )
        .sheet(isPresented: $bindableEnv.isOnboardingPresented, onDismiss: {
            env.onboardingDidClose()
        }) {
            OnboardingView {
                env.markOnboardingShown()
                env.isOnboardingPresented = false
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $mediaPresenter.playerTarget) { target in
            MediaPlayerSheet(target: target)
                .environment(\.palette, activePalette)
                .preferredColorScheme(env.themeMode.colorScheme)
                .tint(activePalette.accent)
        }
        .quickLookPreview($mediaPresenter.quickLookURL)
        .environment(\.palette, activePalette)
        .preferredColorScheme(env.themeMode.colorScheme)
        .tint(activePalette.accent)
        .onAppear {
            if !loggedFirstFrame {
                loggedFirstFrame = true
                let processMs = AppDelegate.elapsedSinceProcessStartMs()
                let appInitMs = max(0, Int((CFAbsoluteTimeGetCurrent() - AppDelegate.didFinishLaunchingTime) * 1000))
                Self.logger.notice("Cold start to first frame: process=\(processMs, privacy: .public) ms, postDidFinishLaunching=\(appInitMs, privacy: .public) ms")
                if env.checkShouldPresentOnboarding() {
                    env.presentOnboarding()
                }
            }
            ensureRouteViewModelsIfNeeded(for: router.path)
            env.bootstrapInBackgroundIfNeeded()
            openUITestPlayerIfRequested()
        }
        .onChange(of: router.path) { _, newPath in
            ensureRouteViewModelsIfNeeded(for: newPath)
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil,
                from: nil,
                for: nil
            )
        }
    }

    private var loginSheetBinding: Binding<Bool> {
        Binding(
            get: { RootModalPresentation.isLoginSheetPresented(for: router) },
            set: { isPresented in
                if !isPresented, router.activeSheet == .login {
                    router.activeSheet = nil
                }
            }
        )
    }

    private var qrScannerCoverBinding: Binding<Bool> {
        Binding(
            get: { RootModalPresentation.isQRScannerPresented(for: router) },
            set: { isPresented in
                if !isPresented, router.activeSheet == .qrScanner {
                    router.activeSheet = nil
                }
            }
        )
    }

    /// UI-test hook: `-LD_UITEST_ISOLATED -LD_UITEST_OPEN_PLAYER <path>` opens the shared in-app player on a local file.
    private func openUITestPlayerIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard LinkDownloaderApp.isUITestIsolated, mediaPresenter.playerTarget == nil,
              let flag = args.firstIndex(of: "-LD_UITEST_OPEN_PLAYER"), flag + 1 < args.count else { return }
        mediaPresenter.playerTarget = MediaPlayerTarget(
            title: "示例已完成视频",
            source: .localFile(URL(fileURLWithPath: args[flag + 1]))
        )
    }

    private func openRecentDownload(_ item: HistoryItem, isCompactDrawer: Bool) {
        let mediaSaver = env.core.mediaSaver
        mediaPresenter.openRecentDownload(
            item,
            isCompactDrawer: isCompactDrawer,
            reduceMotion: reduceMotion,
            router: router
        ) { savedURI in
            await mediaSaver.resolveAsset(savedURI: savedURI)
        }
    }

    private func ensureRouteViewModelsIfNeeded(for path: [AppRoute]) {
        for route in path {
            switch route {
            case .pan:
                if panViewModel == nil {
                    panViewModel = PanViewModel(panEngine: env.panEngine, library: env.core.library)
                }
            case .telegram, .telegramChannel:
                if telegramViewModel == nil {
                    telegramViewModel = TelegramViewModel(panEngine: env.panEngine)
                }
            default:
                break
            }
        }
    }

    @ViewBuilder
    private func mainNavigationStack(showsMenuButton: Bool) -> some View {
        @Bindable var bindableRouter = router

        NavigationStack(path: $bindableRouter.path) {
            HomeView(
                showsMenuButton: showsMenuButton,
                viewModel: homeViewModel
            )
            .background(NavigationStackAccessibilityHider(isHidden: router.isSidebarOpen))
            .navigationDestination(for: AppRoute.self) { route in
                routeDestinationView(for: route)
            }
        }
    }

    @ViewBuilder
    private func routeDestinationView(for route: AppRoute) -> some View {
        switch route {
        case .tasks:
            TasksView(showsMenuButton: false)
        case .library(let sectionID):
            LibraryView(
                initialSectionID: sectionID,
                showsMenuButton: false
            )
        case .pan:
            PanView(
                showsMenuButton: false,
                externalViewModel: panViewModel
            )
        case .telegram:
            TelegramView(
                showsMenuButton: false,
                externalViewModel: telegramViewModel
            )
        case .telegramChannel(let url, let title):
            if let vm = telegramViewModel {
                TelegramDialogDestinationView(url: url, title: title, viewModel: vm)
            } else {
                TelegramDialogDestinationView(
                    url: url,
                    title: title,
                    viewModel: TelegramViewModel(panEngine: env.panEngine)
                )
            }
        case .help:
            HelpView(showsMenuButton: false)
        }
    }
}

/// Native Settings `.sheet` shell matching the Claude iPhone app: hosts its own `NavigationStack(path:)`
/// so nested pages (`RuntimeSelfCheckView`, `LicensesView`, `TermsDisclaimerView`) pop cleanly one level at a time
/// and pull-down dismisses Settings without disturbing the main navigation stack.
private struct SettingsSheetContainer: View {
    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette

    @State private var viewModel: SettingsViewModel?

    var body: some View {
        @Bindable var bindableRouter = router

        NavigationStack(path: $bindableRouter.settingsPath) {
            SettingsView(
                showsMenuButton: false,
                showsDismissButton: true,
                externalViewModel: viewModel
            )
            .navigationDestination(for: SettingsRoute.self) { route in
                switch route {
                case .runtimeSelfCheck:
                    if let vm = viewModel {
                        RuntimeSelfCheckView(
                            viewModel: vm,
                            appShortVersion: appShortVersion,
                            appBuildVersion: appBuildVersion
                        )
                    } else {
                        ProgressView("正在加载内核自检…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(palette.background.ignoresSafeArea())
                    }
                case .licenses:
                    LicensesView()
                case .termsDisclaimer:
                    TermsDisclaimerView()
                }
            }
        }
        .overlay {
            ToastOverlay(message: router.toastMessage, bottomPadding: 28)
        }
        .task(id: env.isEngineReady) {
            if let viewModel {
                // Opened before the engine ran, so its versions were still unknown.
                await viewModel.loadEngineInfo()
                if let diag = viewModel.diagnostics { env.runtimeDiagnostics = diag }
            } else {
                let vm = SettingsViewModel(
                    pythonRuntime: env.core.pythonRuntime,
                    coreUpdateService: env.core.coreUpdateService,
                    netGuard: env.core.netGuard,
                    preferencesStore: env.core.preferencesStore,
                    panEngine: env.panEngine
                )
                viewModel = vm
                await vm.load()
                if let mode = AppThemeMode(rawValue: vm.preferences.themeRawValue) {
                    env.themeMode = mode
                }
                env.oledDark = vm.preferences.oledDark
                env.nickname = vm.preferences.nickname
                SettingsView.syncAvatarData(vm.avatarImageData, to: env)
                if let diag = vm.diagnostics {
                    env.runtimeDiagnostics = diag
                }
            }
        }
    }

    private var appShortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.8.1"
    }

    private var appBuildVersion: String? {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }
}

private struct NavigationStackAccessibilityHider: UIViewRepresentable {
    let isHidden: Bool
    final class ProbeView: UIView {
        var hidesHostedView = false { didSet { apply() } }
        override func didMoveToWindow() { super.didMoveToWindow(); apply() }
        func apply() {
            var r: UIResponder? = self
            while let next = r?.next {
                if let vc = next as? UIViewController {
                    vc.view.accessibilityElementsHidden = hidesHostedView
                    return
                }
                r = next
            }
        }
    }
    func makeUIView(context: Context) -> ProbeView { let v = ProbeView(); v.isUserInteractionEnabled = false; return v }
    func updateUIView(_ uiView: ProbeView, context: Context) { uiView.hidesHostedView = isHidden }
}

/// Fill behind the current page's row in the iPad split view, matching the system's own selected sidebar row.
private struct SplitSidebarSelectionFill: View {
    let fallbackColor: Color

    private static let configuration: UIBackgroundConfiguration = {
        var state = UICellConfigurationState(traitCollection: UITraitCollection(userInterfaceIdiom: .pad))
        state.isSelected = true
        return UIBackgroundConfiguration.listSidebarCell().updated(for: state)
    }()

    var body: some View {
        let configuration = Self.configuration
        RoundedRectangle(cornerRadius: configuration.cornerRadius > 0 ? configuration.cornerRadius : 10)
            .fill(configuration.backgroundColor.map { Color(uiColor: $0) } ?? fallbackColor)
    }
}

/// Claude-inspired sidebar menu using native SwiftUI `List` and `Section`s mirroring Android `Drawer`.
private struct SidebarMenuView: View {
    let isCompactDrawer: Bool
    let onOpenRecentDownload: (HistoryItem) -> Void

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var sectionEditorVM: LibraryViewModel?
    @State private var isSectionEditorPresented: Bool = false
    @State private var pendingDeleteSection: LibrarySection?

    var body: some View {
        VStack(spacing: 0) {
            header
            sidebarList
            Divider()
                .overlay(palette.border)

            footer
        }
        .background(palette.sidebar)
        .sheet(isPresented: $isSectionEditorPresented) {
            if let vm = sectionEditorVM {
                SectionEditorSheet(viewModel: vm) {
                    env.refreshSidebarMetadata()
                }
            }
        }
        .confirmationDialog(
            "删除分区「\(pendingDeleteSection?.name ?? "")」？",
            isPresented: Binding(
                get: { pendingDeleteSection != nil },
                set: { if !$0 { pendingDeleteSection = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = pendingDeleteSection {
                Button("删除分区", role: .destructive) {
                    deleteSection(target)
                }
            }
            Button("取消", role: .cancel) {
                pendingDeleteSection = nil
            }
        } message: {
            Text("分区内的历史记录会保留在「全部」中，不会被删除。")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            SparkMark(size: 24, busy: !env.isEngineReady)
            Text("链接解析下载器")
                .font(AppTypography.brandTitle)
                .foregroundStyle(palette.text)
                .lineLimit(1)
            Spacer()
            Button {
                navigate(.library(sectionID: nil, focusSearch: true))
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(palette.text)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            }
            .accessibilityLabel("搜索历史记录")
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button {
                openSettings()
            } label: {
                HStack(spacing: 10) {
                    avatarView
                    VStack(alignment: .leading, spacing: 1) {
                        Text(env.nickname.isEmpty ? "本地用户" : env.nickname)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.text)
                            .lineLimit(1)
                        Text(engineSubtitle)
                            .font(.caption2)
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                    router.startNewLinkSession()
                }
            } label: {
                Label("解析新链接", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(palette.primary, in: Capsule())
            }
            .buttonStyle(ClaudePressButtonStyle())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var avatarView: some View {
        if let uiImage = env.avatarImage {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFill()
                .frame(width: 36, height: 36)
                .clipShape(Circle())
        } else {
            Circle()
                .fill(palette.tintAccent)
                .frame(width: 36, height: 36)
                .overlay {
                    Text(avatarInitial)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
        }
    }

    private var engineSubtitle: String {
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "2.8.1"
        if !env.isEngineReady {
            return "正在启动内核…"
        }
        if let diag = env.runtimeDiagnostics, !diag.ytdlpVersion.isEmpty {
            return "v\(version) · yt-dlp \(diag.ytdlpVersion)"
        }
        return "v\(version) · 内核就绪"
    }

    private var avatarInitial: String {
        let trimmed = env.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.first.map(String.init) ?? "链"
    }

    /// Rows are buttons in both layouts. Do not use `List(selection:)` here: whenever the selection of a list in a
    /// `NavigationSplitView` sidebar changes, SwiftUI empties the path of the detail `NavigationStack`, so every page
    /// that also moves the selection was closed again right after it opened.
    private var sidebarList: some View {
        List {
            sidebarListContent
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private var sidebarListContent: some View {
        Section {
            sidebarRow(destination: .home)
            sidebarRow(destination: .tasks, badgeCount: env.activeTaskCount)
            sidebarRow(destination: .library())
            sidebarRow(destination: .pan)
            sidebarRow(destination: .telegram)
            settingsSidebarRow
            sidebarRow(destination: .help)
        }

        sectionGroup(title: "视频分区", kind: .video)
        sectionGroup(title: "网盘分区", kind: .pan)

        Section("最近下载") {
            let recentDownloads = env.recentDownloads ?? []
            if recentDownloads.isEmpty {
                Text(recentDownloadsNote)
                    .font(.footnote)
                    .foregroundStyle(palette.textQuaternary)
            } else {
                ForEach(recentDownloads) { item in
                    Button {
                        openRecentDownload(item)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: item.exists ? "play.circle" : "exclamationmark.circle")
                                .font(.caption)
                                .foregroundStyle(item.exists ? palette.accent : palette.textQuaternary)
                            Text(item.title)
                                .lineLimit(1)
                                .foregroundStyle(item.exists ? palette.text : palette.textTertiary)
                        }
                    }
                    .contextMenu {
                        Button {
                            openRecentDownload(item)
                        } label: {
                            Label("打开播放", systemImage: "play.fill")
                        }
                        Button {
                            navigate(.library(sectionID: item.sectionID))
                        } label: {
                            Label("在历史记录中查看", systemImage: "clock.arrow.circlepath")
                        }
                    }
                }
            }
        }
    }

    private var recentDownloadsNote: String {
        if env.recentDownloads != nil { return "下载好的视频会出现在这里" }
        return env.isEngineReady ? "读取下载记录失败" : "正在读取下载记录…"
    }

    private var settingsSidebarRow: some View {
        Button {
            openSettings()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: AppDestination.settings.systemImage)
                    .font(.body)
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 22)
                Text(AppDestination.settings.title)
                    .foregroundStyle(palette.text)
            }
        }
        .listRowBackground(rowBackgroundView(for: .settings))
    }

    private func sidebarRow(destination: AppDestination, badgeCount: Int = 0) -> some View {
        let isSelected = isDestinationSelected(destination)
        let rowLabel = HStack(spacing: 12) {
            Image(systemName: destination.systemImage)
                .font(.body)
                .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
                .frame(width: 22)
            Text(destination.title)
                .foregroundStyle(palette.text)
        }

        return Button {
            navigate(destination)
        } label: {
            rowLabel
        }
        .badge(badgeCount > 0 ? Text("\(badgeCount)").monospacedDigit() : nil)
        .badgeProminence(.increased)
        .contentTransition(.numericText())
        .animation(
            Motion.resolve(.snappy(duration: 0.22), reduceMotion: reduceMotion),
            value: badgeCount
        )
        .listRowBackground(rowBackgroundView(for: destination))
        .accessibilityIdentifier("sidebar-\(destination.persistedState.kind)")
        .accessibilityAddTraits(isSelected && !isCompactDrawer ? .isSelected : [])
    }

    private func rowBackgroundView(for destination: AppDestination) -> AnyView? {
        switch SidebarCompactRowBackground.resolve(
            destination: destination,
            selectedDestination: router.sidebarDestination,
            isCompactDrawer: isCompactDrawer
        ) {
        case .selected where !isCompactDrawer:
            return AnyView(SplitSidebarSelectionFill(fallbackColor: palette.selected))
        case .selected:
            return AnyView(RoundedRectangle(cornerRadius: 10).fill(palette.selected))
        case .clear:
            return AnyView(RoundedRectangle(cornerRadius: 10).fill(.clear))
        case .systemDefault:
            return nil
        }
    }

    private func isDestinationSelected(_ candidate: AppDestination) -> Bool {
        router.sidebarDestination == candidate
    }

    @ViewBuilder
    private func sectionGroup(title: String, kind: SectionKind) -> some View {
        let items = env.sections.filter { $0.kind == kind && !$0.isHidden }
        Section {
            if items.isEmpty {
                Button {
                    openSectionEditor()
                } label: {
                    Label("新建或管理分区", systemImage: "folder.badge.plus")
                        .font(.footnote)
                        .foregroundStyle(palette.textTertiary)
                }
            } else {
                ForEach(items) { section in
                    let sectionDestination = AppDestination.library(sectionID: section.id)
                    let isSelected = isDestinationSelected(sectionDestination)
                    let sectionLabel = HStack {
                        SectionIconView(
                            iconKey: section.iconName,
                            size: 15,
                            fallbackColor: isSelected ? palette.accent : palette.textSecondary,
                            preferBrandColor: true
                        )
                        .frame(width: 22)
                        Text(section.name)
                            .foregroundStyle(palette.text)
                    }
                    Button {
                        navigate(sectionDestination)
                    } label: {
                        sectionLabel
                    }
                    .listRowBackground(rowBackgroundView(for: sectionDestination))
                    .accessibilityIdentifier("sidebar-section-\(section.id)")
                    .accessibilityAddTraits(isSelected && !isCompactDrawer ? .isSelected : [])
                    .badge(section.itemCount > 0 ? Text("\(section.itemCount)").monospacedDigit() : nil)
                    .contentTransition(.numericText())
                    .animation(
                        Motion.resolve(.snappy(duration: 0.22), reduceMotion: reduceMotion),
                        value: section.itemCount
                    )
                    .contextMenu {
                        Button {
                            openSectionEditor()
                        } label: {
                            Label("管理分区", systemImage: "pencil")
                        }
                        Button {
                            hideSection(section)
                        } label: {
                            Label("隐藏此分区", systemImage: "eye.slash")
                        }
                        if !section.isBuiltin {
                            Button(role: .destructive) {
                                pendingDeleteSection = section
                            } label: {
                                Label("删除分区", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text(title)
                Spacer()
                Button {
                    openSectionEditor()
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("管理\(title)")
            }
        }
    }

    private func openSectionEditor() {
        Task {
            let vm = LibraryViewModel(
                library: env.core.library,
                mediaSaver: env.core.mediaSaver,
                muxer: env.media.muxer
            )
            await vm.reload()
            sectionEditorVM = vm
            isSectionEditorPresented = true
        }
    }

    private func hideSection(_ section: LibrarySection) {
        Task {
            do {
                try await env.core.library.setSectionHidden(id: section.id, hidden: true)
                env.refreshSidebarMetadata()
                router.showToast("已隐藏分区「\(section.name)」")
            } catch {
                router.showToast("隐藏分区失败：\(error.localizedDescription)")
            }
        }
    }

    private func deleteSection(_ section: LibrarySection) {
        pendingDeleteSection = nil
        Task {
            do {
                _ = try await env.core.library.deleteSection(id: section.id)
                if case .library(let activeSectionID, _) = router.sidebarDestination,
                   activeSectionID == section.id {
                    router.navigate(to: .library())
                }
                env.refreshSidebarMetadata()
                router.showToast("已删除分区「\(section.name)」")
            } catch {
                router.showToast("删除分区失败：\(error.localizedDescription)")
            }
        }
    }

    private func openRecentDownload(_ item: HistoryItem) {
        onOpenRecentDownload(item)
    }

    private func openSettings() {
        if isCompactDrawer {
            withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                router.openSettings()
            }
        } else {
            router.openSettings()
        }
    }

    private func navigate(_ destination: AppDestination) {
        if isCompactDrawer {
            withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                router.navigate(to: destination)
            }
        } else {
            router.navigate(to: destination)
        }
    }
}

#Preview("Populated") {
    RootView()
        .environment(AppRouter())
        .environment(AppEnvironment.preview)
}

#Preview("Empty") {
    RootView()
        .environment(AppRouter())
        .environment(AppEnvironment.emptyPreview)
}
