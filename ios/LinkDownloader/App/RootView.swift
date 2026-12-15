import CoreKit
import PanKit
import QuickLook
import SwiftUI
import UIKit
import os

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
    @State private var hasVisitedHome = false
    @State private var hasVisitedPan = false
    @State private var isOnboardingPresented = false

    private static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "Startup")

    private var activePalette: Palette {
        let effectiveScheme = env.themeMode.colorScheme ?? systemColorScheme
        return Palette.resolve(colorScheme: effectiveScheme, oledDark: env.oledDark)
    }

    var body: some View {
        @Bindable var bindableRouter = router

        Group {
            if horizontalSizeClass == .regular {
                NavigationSplitView(columnVisibility: $splitVisibility) {
                    SidebarMenuView(isCompactDrawer: false)
                } detail: {
                    destinationView(for: router.destination, showsMenuButton: false)
                }
            } else {
                SidebarContainer(
                    isOpen: $bindableRouter.isSidebarOpen,
                    edgeDragEnabled: true
                ) {
                    SidebarMenuView(isCompactDrawer: true)
                } content: {
                    destinationView(for: router.destination, showsMenuButton: true)
                }
            }
        }
        .overlay {
            ToastOverlay(
                message: router.toastMessage,
                bottomPadding: router.destination == .home ? 124 : 28
            )
        }
        .sheet(item: $bindableRouter.activeSheet) { sheet in
            switch sheet {
            case .login:
                LoginView()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            case .qrScanner:
                QRScannerView()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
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
        .sheet(isPresented: $isOnboardingPresented, onDismiss: {
            env.markOnboardingShown()
        }) {
            OnboardingView {
                env.markOnboardingShown()
                isOnboardingPresented = false
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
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
                    isOnboardingPresented = true
                }
            }
            recordVisitedDestination(router.destination)
            env.bootstrapInBackgroundIfNeeded()
        }
        .onChange(of: router.destination) { _, newDestination in
            recordVisitedDestination(newDestination)
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil,
                from: nil,
                for: nil
            )
        }
    }

    private func recordVisitedDestination(_ destination: AppDestination) {
        switch destination {
        case .home:
            if !hasVisitedHome { hasVisitedHome = true }
        case .pan:
            if !hasVisitedPan { hasVisitedPan = true }
        default:
            break
        }
    }

    private func destinationTransitionKey(for destination: AppDestination) -> String {
        switch destination {
        case .home: return "home"
        case .tasks: return "tasks"
        case .library: return "library"
        case .pan: return "pan"
        case .telegram: return "telegram"
        case .settings: return "settings"
        case .help: return "help"
        }
    }

    @ViewBuilder
    private func destinationView(for destination: AppDestination, showsMenuButton: Bool) -> some View {
        let isHome = destination == .home
        let isPan = destination == .pan
        let transitionKey = destinationTransitionKey(for: destination)

        ZStack {
            if isHome || hasVisitedHome {
                HomeView(showsMenuButton: showsMenuButton)
                    .opacity(isHome ? 1 : 0)
                    .allowsHitTesting(isHome)
                    .accessibilityHidden(!isHome)
                    .zIndex(isHome ? 1 : 0)
            }

            if isPan || hasVisitedPan {
                PanView(showsMenuButton: showsMenuButton)
                    .opacity(isPan ? 1 : 0)
                    .allowsHitTesting(isPan)
                    .accessibilityHidden(!isPan)
                    .zIndex(isPan ? 1 : 0)
            }

            if !isHome && !isPan {
                secondaryDestinationView(for: destination, showsMenuButton: showsMenuButton)
                    .id(transitionKey)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .animation(
            Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion),
            value: transitionKey
        )
    }

    @ViewBuilder
    private func secondaryDestinationView(for destination: AppDestination, showsMenuButton: Bool) -> some View {
        switch destination {
        case .tasks:
            TasksView(showsMenuButton: showsMenuButton)
        case .library(let sectionID, let focusSearch):
            LibraryView(
                initialSectionID: sectionID,
                initiallyFocusSearch: focusSearch,
                showsMenuButton: showsMenuButton
            )
        case .telegram:
            TelegramView(showsMenuButton: showsMenuButton)
        case .settings:
            SettingsView(showsMenuButton: showsMenuButton)
        case .help:
            HelpView(showsMenuButton: showsMenuButton)
        case .home, .pan:
            EmptyView()
        }
    }
}

/// Claude-inspired sidebar menu using native SwiftUI `List` and `Section`s mirroring Android `Drawer`.
private struct SidebarMenuView: View {
    let isCompactDrawer: Bool

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var sectionEditorVM: LibraryViewModel?
    @State private var isSectionEditorPresented: Bool = false
    @State private var pendingDeleteSection: LibrarySection?
    @State private var quickLookURL: URL?
    @State private var playerTarget: MediaPlayerTarget?

    private static let playableExtensions: Set<String> = ["mp4", "mov", "m4v", "m4a", "mp3", "aac", "wav"]

    var body: some View {
        VStack(spacing: 0) {
            header
            List {
                Section {
                    sidebarRow(destination: .home)
                    sidebarRow(destination: .tasks, badgeCount: env.activeTaskCount)
                    sidebarRow(destination: .library())
                    sidebarRow(destination: .pan)
                    sidebarRow(destination: .telegram)
                    sidebarRow(destination: .settings)
                    sidebarRow(destination: .help)
                }

                sectionGroup(title: "视频分区", kind: .video)
                sectionGroup(title: "网盘分区", kind: .pan)

                Section("最近下载") {
                    if env.recentDownloads.isEmpty {
                        Text("下载好的视频会出现在这里")
                            .font(.footnote)
                            .foregroundStyle(palette.textQuaternary)
                    } else {
                        ForEach(env.recentDownloads) { item in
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
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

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
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .sheet(item: $playerTarget) { target in
            MediaPlayerSheet(target: target)
        }
        .quickLookPreview($quickLookURL)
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
                navigate(.settings)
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

    @ViewBuilder
    private func sidebarRow(destination: AppDestination, badgeCount: Int = 0) -> some View {
        let isSelected = isDestinationSelected(destination)
        Button {
            navigate(destination)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: destination.systemImage)
                    .font(.body)
                    .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
                    .frame(width: 22)
                Text(destination.title)
                    .foregroundStyle(palette.text)
            }
        }
        .badge(badgeCount > 0 ? Text("\(badgeCount)").monospacedDigit() : nil)
        .badgeProminence(.increased)
        .contentTransition(.numericText())
        .animation(
            Motion.resolve(.snappy(duration: 0.22), reduceMotion: reduceMotion),
            value: badgeCount
        )
        .listRowBackground(
            isSelected
                ? RoundedRectangle(cornerRadius: 10).fill(palette.selected)
                : RoundedRectangle(cornerRadius: 10).fill(.clear)
        )
    }

    private func isDestinationSelected(_ candidate: AppDestination) -> Bool {
        switch (router.destination, candidate) {
        case (.library(let activeSection, _), .library(let candidateSection, _)):
            return activeSection == candidateSection
        default:
            return router.destination == candidate
        }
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
                    let isSelected = isDestinationSelected(.library(sectionID: section.id))
                    Button {
                        navigate(.library(sectionID: section.id))
                    } label: {
                        HStack {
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
                    }
                    .badge(section.itemCount > 0 ? Text("\(section.itemCount)").monospacedDigit() : nil)
                    .contentTransition(.numericText())
                    .animation(
                        Motion.resolve(.snappy(duration: 0.22), reduceMotion: reduceMotion),
                        value: section.itemCount
                    )
                    .listRowBackground(
                        isSelected
                            ? RoundedRectangle(cornerRadius: 10).fill(palette.selected)
                            : RoundedRectangle(cornerRadius: 10).fill(.clear)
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
                if case .library(let activeSectionID, _) = router.destination,
                   activeSectionID == section.id {
                    router.destination = .library()
                }
                env.refreshSidebarMetadata()
                router.showToast("已删除分区「\(section.name)」")
            } catch {
                router.showToast("删除分区失败：\(error.localizedDescription)")
            }
        }
    }

    private func openRecentDownload(_ item: HistoryItem) {
        if isCompactDrawer {
            withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                router.isSidebarOpen = false
            }
        }
        guard !item.savedURI.isEmpty else {
            router.navigate(to: .library(sectionID: item.sectionID))
            return
        }
        Task {
            let asset = await env.core.mediaSaver.resolveAsset(savedURI: item.savedURI)
            switch asset {
            case .photoLibrary(let localID):
                playerTarget = MediaPlayerTarget(
                    title: item.title,
                    source: .photoLibrary(localIdentifier: localID)
                )
            case .localFile(let url):
                if Self.playableExtensions.contains(url.pathExtension.lowercased()) {
                    playerTarget = MediaPlayerTarget(
                        title: item.title,
                        source: .localFile(url)
                    )
                } else {
                    quickLookURL = url
                }
            case .missing:
                router.navigate(to: .library(sectionID: item.sectionID))
                router.showToast("原文件不存在或已被移动，已定位到历史记录")
            }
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
