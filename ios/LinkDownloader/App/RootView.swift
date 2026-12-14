import CoreKit
import SwiftUI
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
                    edgeDragEnabled: router.destination == .home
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
                LoginPlaceholderView()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            case .qrScanner:
                QRPlaceholderView()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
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
            }
            env.bootstrapInBackgroundIfNeeded()
        }
    }

    @ViewBuilder
    private func destinationView(for destination: AppDestination, showsMenuButton: Bool) -> some View {
        switch destination {
        case .home:
            HomeView(showsMenuButton: showsMenuButton)
        case .tasks:
            TasksView(showsMenuButton: showsMenuButton)
        case .library(let sectionID, let focusSearch):
            LibraryView(
                initialSectionID: sectionID,
                initiallyFocusSearch: focusSearch,
                showsMenuButton: showsMenuButton
            )
        case .pan:
            PanPlaceholderView(showsMenuButton: showsMenuButton)
        case .telegram:
            TelegramPlaceholderView(showsMenuButton: showsMenuButton)
        case .settings:
            SettingsView(showsMenuButton: showsMenuButton)
        case .help:
            HelpView(showsMenuButton: showsMenuButton)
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

    var body: some View {
        VStack(spacing: 0) {
            header
            List {
                Section {
                    sidebarRow(destination: .home)
                    sidebarRow(destination: .tasks, badge: env.activeTaskCount > 0 ? "\(env.activeTaskCount)" : nil)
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
                                router.navigate(to: .library())
                            } label: {
                                Text(item.title)
                                    .lineLimit(1)
                                    .foregroundStyle(item.exists ? palette.text : palette.textTertiary)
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
    }

    private var header: some View {
        HStack(spacing: 10) {
            SparkMark(size: 24)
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
                    Circle()
                        .fill(palette.tintAccent)
                        .frame(width: 36, height: 36)
                        .overlay {
                            Text(avatarInitial)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.accent)
                        }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(env.nickname.isEmpty ? "本地用户" : env.nickname)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.text)
                        Text("iOS M0 骨架")
                            .font(.caption2)
                            .foregroundStyle(palette.textTertiary)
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

    private var avatarInitial: String {
        let trimmed = env.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.first.map(String.init) ?? "链"
    }

    @ViewBuilder
    private func sidebarRow(destination: AppDestination, badge: String? = nil) -> some View {
        let isSelected = router.destination == destination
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
                Spacer()
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.onAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(palette.brand, in: Capsule())
                }
            }
        }
        .listRowBackground(
            isSelected
                ? RoundedRectangle(cornerRadius: 10).fill(palette.selected)
                : RoundedRectangle(cornerRadius: 10).fill(.clear)
        )
    }

    @ViewBuilder
    private func sectionGroup(title: String, kind: SectionKind) -> some View {
        let items = env.sections.filter { $0.kind == kind }
        Section(title) {
            if items.isEmpty {
                Text("暂无分区")
                    .font(.footnote)
                    .foregroundStyle(palette.textQuaternary)
            } else {
                ForEach(items) { section in
                    Button {
                        navigate(.library(sectionID: section.id))
                    } label: {
                        HStack {
                            Image(systemName: section.iconName)
                                .foregroundStyle(palette.textSecondary)
                            Text(section.name)
                                .foregroundStyle(palette.text)
                            Spacer()
                            if section.itemCount > 0 {
                                Text("\(section.itemCount)")
                                    .font(.footnote)
                                    .foregroundStyle(palette.textQuaternary)
                            }
                        }
                    }
                }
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

#Preview {
    RootView()
        .environment(AppRouter())
        .environment(AppEnvironment.preview)
}
