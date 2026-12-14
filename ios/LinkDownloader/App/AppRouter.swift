import Foundation
import Observation

/// Top-level destinations mirroring the Android app's pages (PLAN.md §4 / §10).
enum AppDestination: Hashable, Identifiable, Sendable {
    case home
    case tasks
    case library(sectionID: Int64? = nil, focusSearch: Bool = false)
    case pan
    case telegram
    case settings
    case help

    var id: Self { self }

    var title: String {
        switch self {
        case .home: return "首页"
        case .tasks: return "下载"
        case .library: return "历史记录"
        case .pan: return "网盘"
        case .telegram: return "Telegram"
        case .settings: return "设置"
        case .help: return "新手帮助"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "sparkles"
        case .tasks: return "arrow.down.circle"
        case .library: return "clock.arrow.circlepath"
        case .pan: return "externaldrive"
        case .telegram: return "paperplane"
        case .settings: return "gearshape"
        case .help: return "questionmark.circle"
        }
    }
}

enum AppSheet: Identifiable, Hashable, Sendable {
    case login
    case qrScanner

    var id: Self { self }
}

/// Main-thread navigation & ephemeral UI state router.
@Observable
@MainActor
final class AppRouter {
    var destination: AppDestination = .home
    var isSidebarOpen: Bool = false
    var activeSheet: AppSheet?
    var pendingInputText: String = ""
    var toastMessage: String?

    private var toastTask: Task<Void, Never>?

    func navigate(to target: AppDestination) {
        destination = target
        isSidebarOpen = false
    }

    func startNewLinkSession() {
        destination = .home
        isSidebarOpen = false
    }

    func showToast(_ message: String, durationSeconds: Double = 2.4) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(durationSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    /// Handles `linkdl://parse?url=...` deep links (PLAN.md §7).
    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "linkdl" else { return }
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let rawTarget = components.queryItems?.first(where: { $0.name == "url" })?.value,
           !rawTarget.isEmpty {
            pendingInputText = rawTarget
            destination = .home
            isSidebarOpen = false
            showToast("已接收链接（解析内核将于 M1/M2 接入）")
        }
    }
}
