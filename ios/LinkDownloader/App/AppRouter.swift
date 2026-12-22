import Foundation
import Observation
import PanKit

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

    /// Stable persisted representation omitting transient `focusSearch` state.
    struct PersistedState: Codable, Equatable, Sendable {
        let kind: String
        let sectionID: Int64?
    }

    var persistedState: PersistedState {
        switch self {
        case .home:
            return PersistedState(kind: "home", sectionID: nil)
        case .tasks:
            return PersistedState(kind: "tasks", sectionID: nil)
        case .library(let sectionID, _):
            return PersistedState(kind: "library", sectionID: sectionID)
        case .pan:
            return PersistedState(kind: "pan", sectionID: nil)
        case .telegram:
            return PersistedState(kind: "telegram", sectionID: nil)
        case .settings:
            return PersistedState(kind: "settings", sectionID: nil)
        case .help:
            return PersistedState(kind: "help", sectionID: nil)
        }
    }

    init(persisted: PersistedState) {
        switch persisted.kind {
        case "tasks":
            self = .tasks
        case "library":
            self = .library(sectionID: persisted.sectionID, focusSearch: false)
        case "pan":
            self = .pan
        case "telegram":
            self = .telegram
        case "settings":
            self = .settings
        case "help":
            self = .help
        default:
            self = .home
        }
    }
}

/// Typed routes pushed onto the single main `NavigationStack(path:)` (Home is always the root).
enum AppRoute: Hashable, Sendable {
    case tasks
    case library(sectionID: Int64? = nil)
    case pan
    case telegram
    case telegramChannel(url: String, title: String)
    case help
}

/// Typed sub-routes pushed inside the Settings sheet's own `NavigationStack(path:)`.
enum SettingsRoute: Hashable, Sendable {
    case runtimeSelfCheck
    case licenses
    case termsDisclaimer
}

enum AppSheet: Identifiable, Hashable, Sendable {
    case login
    case qrScanner

    var id: Self { self }
}

/// Main-thread navigation & ephemeral UI state router with optional destination persistence.
@Observable
@MainActor
final class AppRouter {
    nonisolated static let persistedDestinationKey = "io.github.klaragraff.linkdownloader.router.destination.v1"

    /// Single source of truth for the main `NavigationStack(path:)`. Home is always the implicit root when empty.
    var path: [AppRoute] = [] {
        didSet {
            NSLog("%@", "LDNAV path \(oldValue) -> \(path)\n" + Thread.callStackSymbols.prefix(14).joined(separator: "\n"))
            for (i, frame) in Thread.callStackSymbols.prefix(30).enumerated() where i >= 6 {
                let p = frame.split(separator: " ", omittingEmptySubsequences: true)
                NSLog("%@", "LDNAV frame \(path.count) #\(i) \(p.count > 3 ? p[1] + " " + p[3] : "")")
            }
            guard oldValue != path else { return }
            syncAfterNavigationChange()
        }
    }

    /// Settings opens as a native `.sheet` with its own `NavigationStack(path:)`, never via swipe or main stack push.
    var isSettingsSheetPresented: Bool = false {
        didSet {
            guard oldValue != isSettingsSheetPresented else { return }
            if !isSettingsSheetPresented && !settingsPath.isEmpty {
                settingsPath.removeAll()
            }
            syncAfterNavigationChange()
        }
    }

    /// Navigation stack path inside the Settings sheet (`RuntimeSelfCheckView`, `LicensesView`, `TermsDisclaimerView`).
    var settingsPath: [SettingsRoute] = []

    /// Monotonic counter incremented each time sidebar search is tapped so `LibraryView` re-focuses search repeatedly.
    var searchFocusNonce: UInt64 = 0

    /// Transient flag indicating whether the active library route requested immediate search focus.
    private(set) var shouldFocusLibrarySearch: Bool = false

    /// Compact sidebar left-edge drag is enabled strictly at the Home root (`path.isEmpty` and Settings sheet closed).
    var isSidebarEdgeDragEnabled: Bool {
        path.isEmpty && !isSettingsSheetPresented
    }

    /// Underlying sidebar selection (ignoring transient `focusSearch` and the Settings modal sheet).
    var sidebarDestination: AppDestination {
        switch path.last {
        case nil:
            return .home
        case .tasks:
            return .tasks
        case .library(let sectionID):
            return .library(sectionID: sectionID, focusSearch: false)
        case .pan:
            return .pan
        case .telegram, .telegramChannel:
            return .telegram
        case .help:
            return .help
        }
    }

    /// Compatibility top-level destination derived from `isSettingsSheetPresented` and `path`.
    var destination: AppDestination {
        get {
            if isSettingsSheetPresented {
                return .settings
            }
            switch path.last {
            case nil:
                return .home
            case .tasks:
                return .tasks
            case .library(let sectionID):
                return .library(sectionID: sectionID, focusSearch: shouldFocusLibrarySearch)
            case .pan:
                return .pan
            case .telegram, .telegramChannel:
                return .telegram
            case .help:
                return .help
            }
        }
        set {
            navigate(to: newValue)
        }
    }
    var isSidebarOpen: Bool = false
    var activeSheet: AppSheet?
    var pendingInputText: String = ""
    var shouldAutoSubmitPendingInput: Bool = false
    /// Compatibility alias used by LibraryView re-parse flow (#46).
    var pendingAutoSubmit: Bool {
        get { shouldAutoSubmitPendingInput }
        set { shouldAutoSubmitPendingInput = newValue }
    }
    var pendingInputNonce: UInt64 = 0
    var pendingPanLinks: [PanLink] = []
    var pendingTelegramLinks: [TelegramLink] = []
    var toastMessage: String?

    var hasQueuedPanLinks: Bool { !queuedPanPayload.isEmpty }
    var hasQueuedTelegramLinks: Bool { !queuedTelegramPayload.isEmpty }

    private let persistenceDefaults: UserDefaults?
    private let persistenceKey: String
    let torrentCachesDirectory: URL
    private var toastTask: Task<Void, Never>?
    private var queuedPanPayload: String = ""
    private var queuedTelegramPayload: String = ""

    init(
        userDefaults: UserDefaults? = nil,
        persistenceKey: String = AppRouter.persistedDestinationKey,
        restorePersistedDestination: Bool = false,
        torrentCachesDirectory: URL? = nil
    ) {
        self.persistenceDefaults = userDefaults
        self.persistenceKey = persistenceKey
        self.torrentCachesDirectory = torrentCachesDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        if restorePersistedDestination,
           let defaults = userDefaults,
           let data = defaults.data(forKey: persistenceKey),
           let saved = try? JSONDecoder().decode(AppDestination.PersistedState.self, from: data) {
            applyRestoredDestination(AppDestination(persisted: saved))
        }
    }

    func push(_ route: AppRoute) {
        NSLog("%@", "LDNAV push \(route)")
        isSidebarOpen = false
        if isSettingsSheetPresented {
            settingsPath.removeAll()
            isSettingsSheetPresented = false
        }
        shouldFocusLibrarySearch = false
        if path.last != route {
            path.append(route)
        }
    }

    func openSettings(route: SettingsRoute? = nil) {
        isSidebarOpen = false
        settingsPath = route.map { [$0] } ?? []
        isSettingsSheetPresented = true
    }

    func pushSettings(_ route: SettingsRoute) {
        isSidebarOpen = false
        if !isSettingsSheetPresented {
            isSettingsSheetPresented = true
        }
        if settingsPath.last != route {
            settingsPath.append(route)
        }
    }

    func dismissSettings() {
        settingsPath.removeAll()
        isSettingsSheetPresented = false
    }

    @discardableResult
    func pop() -> Bool {
        if isSettingsSheetPresented {
            if !settingsPath.isEmpty {
                settingsPath.removeLast()
                return true
            }
            isSettingsSheetPresented = false
            return true
        }
        guard !path.isEmpty else { return false }
        path.removeLast()
        return true
    }

    func popToRoot() {
        settingsPath.removeAll()
        isSettingsSheetPresented = false
        shouldFocusLibrarySearch = false
        if !path.isEmpty {
            path.removeAll()
        }
        isSidebarOpen = false
    }

    func navigate(to target: AppDestination) {
        isSidebarOpen = false
        switch target {
        case .home:
            popToRoot()
        case .settings:
            openSettings()
        case .tasks:
            isSettingsSheetPresented = false
            shouldFocusLibrarySearch = false
            path = [.tasks]
        case .library(let sectionID, let focusSearch):
            isSettingsSheetPresented = false
            shouldFocusLibrarySearch = focusSearch
            if focusSearch {
                searchFocusNonce &+= 1
            }
            path = [.library(sectionID: sectionID)]
        case .pan:
            isSettingsSheetPresented = false
            shouldFocusLibrarySearch = false
            path = [.pan]
        case .telegram:
            isSettingsSheetPresented = false
            shouldFocusLibrarySearch = false
            path = [.telegram]
        case .help:
            isSettingsSheetPresented = false
            shouldFocusLibrarySearch = false
            path = [.help]
        }
    }

    func startNewLinkSession() {
        popToRoot()
    }

    /// Stages detected Pan / BT links (preserving full `PanLink` including `pwd`) for `PanView`.
    /// When `navigateNow` is `false` (mixed input staying on Home), the payload is promoted to
    /// `pendingInputText` automatically as soon as the user navigates to `.pan`.
    func stagePanLinks(_ links: [PanLink], payload: String, navigateNow: Bool) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingPanLinks = links
        queuedPanPayload = trimmed
        if navigateNow {
            navigate(to: .pan)
            promoteQueuedInputForDestination()
        }
    }

    /// Stages detected Telegram links for `TelegramView`.
    /// When `navigateNow` is `false` (mixed input), the payload is promoted to `pendingInputText`
    /// automatically as soon as the user navigates to `.telegram`.
    func stageTelegramLinks(_ links: [TelegramLink], payload: String, navigateNow: Bool) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingTelegramLinks = links
        queuedTelegramPayload = trimmed
        if navigateNow {
            navigate(to: .telegram)
            promoteQueuedInputForDestination()
        }
    }

    func deliverPendingInput(_ rawTarget: String, autoSubmit: Bool, toast: String? = nil) {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingInputText = trimmed
        shouldAutoSubmitPendingInput = autoSubmit
        pendingInputNonce &+= 1
        popToRoot()
        if let toast, !toast.isEmpty {
            showToast(toast)
        }
    }

    private func applyRestoredDestination(_ restored: AppDestination) {
        switch restored {
        case .home:
            path = []
            isSettingsSheetPresented = false
        case .settings:
            path = []
            isSettingsSheetPresented = true
        case .tasks:
            path = [.tasks]
            isSettingsSheetPresented = false
        case .library(let sectionID, _):
            path = [.library(sectionID: sectionID)]
            isSettingsSheetPresented = false
        case .pan:
            path = [.pan]
            isSettingsSheetPresented = false
        case .telegram:
            path = [.telegram]
            isSettingsSheetPresented = false
        case .help:
            path = [.help]
            isSettingsSheetPresented = false
        }
    }

    private func syncAfterNavigationChange() {
        if case .library = path.last {
            // Preserve transient `shouldFocusLibrarySearch` while staying on Library.
        } else {
            shouldFocusLibrarySearch = false
        }
        persistDestinationIfConfigured()
        promoteQueuedInputForDestination()
    }

    private func promoteQueuedInputForDestination() {
        switch path.last {
        case .pan where !queuedPanPayload.isEmpty:
            let payload = queuedPanPayload
            queuedPanPayload = ""
            shouldAutoSubmitPendingInput = false
            pendingInputText = payload
            pendingInputNonce &+= 1
        case .telegram where !queuedTelegramPayload.isEmpty:
            let payload = queuedTelegramPayload
            queuedTelegramPayload = ""
            shouldAutoSubmitPendingInput = false
            pendingInputText = payload
            pendingInputNonce &+= 1
        default:
            break
        }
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

    /// Handles `linkdl://parse?url=...`, `linkdl://open?tab=...`, `magnet:?...`, `thunder://...`,
    /// and system-opened local `.torrent` file URLs (Files / WeChat "Open in...").
    func handleIncomingURL(_ url: URL) {
        if url.isFileURL, TorrentImporter.isTorrentFileURL(url) {
            Task { [weak self] in
                await self?.handleIncomingTorrentURL(url)
            }
            return
        }

        let scheme = (url.scheme ?? "").lowercased()
        switch scheme {
        case "magnet":
            deliverPendingInput(url.absoluteString, autoSubmit: true, toast: "已接收磁力链接，开始解析")
            return
        case "thunder":
            deliverPendingInput(url.absoluteString, autoSubmit: true, toast: "已接收迅雷链接，开始解析")
            return
        case "linkdl":
            break
        default:
            return
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }

        let host = (components.host ?? "").lowercased()
        if host == "open",
           let tab = components.queryItems?.first(where: { $0.name == "tab" })?.value?.lowercased() {
            let restored = AppDestination(persisted: AppDestination.PersistedState(kind: tab, sectionID: nil))
            navigate(to: restored)
            return
        }

        if let rawTarget = components.queryItems?.first(where: { $0.name == "url" })?.value,
           !rawTarget.isEmpty {
            deliverPendingInput(rawTarget, autoSubmit: true, toast: "已接收链接，开始解析")
        }
    }

    func handleIncomingTorrentURL(_ url: URL) async {
        do {
            let cachedURL = try await TorrentImporter.importTorrent(
                from: url,
                cachesDirectory: torrentCachesDirectory
            )
            deliverPendingInput(cachedURL.path, autoSubmit: true, toast: "已导入种子文件，开始解析")
        } catch {
            showToast("打开种子文件失败：\(error.localizedDescription)")
        }
    }

    private func persistDestinationIfConfigured() {
        guard let defaults = persistenceDefaults else { return }
        if let data = try? JSONEncoder().encode(destination.persistedState) {
            defaults.set(data, forKey: persistenceKey)
        }
    }
}
