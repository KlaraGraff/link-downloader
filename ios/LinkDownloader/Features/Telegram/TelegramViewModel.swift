import Foundation
import Observation
import PanKit
import SwiftUI

/// ViewModel contract for `TelegramView` (owned and completed by WO-06).
@Observable
@MainActor
final class TelegramViewModel {
    static let savedMessagesURL = "tg://saved"

    private let panEngine: any PanEngine

    var status: TelegramStatus = TelegramStatus() {
        didSet { hasStatus = true }
    }
    /// False until the status was read; until then nobody knows whether the user is signed in.
    private(set) var hasStatus = false
    var loginState: TelegramLoginState?
    var dialogs: [TelegramDialog] = []
    var dialogSearchQuery: String = ""
    var linkInput: String = ""
    var activeChannel: TelegramOpenResult?
    var selectedKind: TelegramMediaKind = .video
    var itemsByKind: [TelegramMediaKind: [TelegramMediaItem]] = [:] {
        didSet { recomputeSelectedBytesTotal() }
    }
    var scanResultByKind: [TelegramMediaKind: TelegramScanResult] = [:]
    var selectedItemIDs: Set<String> = [] {
        didSet { recomputeSelectedBytesTotal() }
    }
    private(set) var selectedBytesTotal: Int64 = 0
    var queuedItemIDs: Set<String> = []
    var filterText: String = ""
    var isLoading: Bool = false
    var isScanning: Bool = false
    var isAddingTasks: Bool = false
    var scanProgressNote: String = ""
    var errorMessage: String?

    private var eventTask: Task<Void, Never>?
    private var activeScanTask: Task<Void, Never>?
    private var scanSequence = 0

    init(panEngine: any PanEngine = FakePanEngine()) {
        self.panEngine = panEngine
    }

    // MARK: - Computed Projections

    var visibleItems: [TelegramMediaItem] {
        let list = itemsByKind[selectedKind] ?? []
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return list }
        return list.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.caption.localizedCaseInsensitiveContains(query)
                || $0.name.localizedCaseInsensitiveContains(query)
        }
    }

    var filteredDialogs: [TelegramDialog] {
        let query = dialogSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return dialogs }
        return dialogs.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.username.localizedCaseInsensitiveContains(query)
                || $0.url.localizedCaseInsensitiveContains(query)
        }
    }

    var availableKinds: [TelegramMediaKind] {
        var kinds: [TelegramMediaKind] = []
        if let channel = activeChannel, !channel.postItems.isEmpty {
            kinds.append(.post)
        }
        kinds.append(contentsOf: TelegramMediaKind.scanKinds)
        return kinds
    }

    var currentScanResult: TelegramScanResult? {
        scanResultByKind[selectedKind]
    }

    private func recomputeSelectedBytesTotal() {
        guard !selectedItemIDs.isEmpty else {
            if selectedBytesTotal != 0 { selectedBytesTotal = 0 }
            return
        }
        var seen: Set<String> = []
        var total: Int64 = 0
        for list in itemsByKind.values {
            for item in list where selectedItemIDs.contains(item.id) && seen.insert(item.id).inserted {
                if item.sizeBytes > 0 {
                    total += item.sizeBytes
                }
            }
        }
        if selectedBytesTotal != total {
            selectedBytesTotal = total
        }
    }

    // MARK: - Event Streaming (`tgScanProgress`)

    func startEventListener() {
        guard eventTask == nil else { return }
        let engine = panEngine
        eventTask = Task.detached(priority: .utility) { [weak self] in
            let stream = await engine.events()
            for await event in stream {
                guard !Task.isCancelled else { break }
                switch event {
                case .tgScanProgress, .fatal:
                    await MainActor.run { [weak self] in
                        self?.handleEngineEvent(event)
                    }
                default:
                    continue
                }
            }
        }
    }

    func stopEventListener() {
        eventTask?.cancel()
        eventTask = nil
    }

    func handleEngineEvent(_ event: PanEngineEvent) {
        switch event {
        case .tgScanProgress(let progress):
            guard let activeSession = activeChannel?.sessionID,
                  activeSession == progress.sessionID,
                  progress.kind == selectedKind.rawValue else { return }
            scanProgressNote = progress.total > 0
                ? "正在扫描 \(progress.loaded) / \(progress.total)"
                : "正在扫描 \(progress.loaded) 项"
        case .fatal(let message):
            errorMessage = message
        default:
            break
        }
    }

    // MARK: - Auth & API Credentials

    func refreshStatus() async {
        do {
            status = try await panEngine.tgStatus()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveAPICredentials(apiID: Int, apiHash: String) async throws {
        status = try await panEngine.tgSetAPI(apiID: apiID, apiHash: apiHash.trimmingCharacters(in: .whitespacesAndNewlines))
        errorMessage = nil
    }

    func startQRLogin() async throws {
        loginState = try await panEngine.tgLoginQR()
        errorMessage = nil
    }

    @discardableResult
    func pollLoginState() async throws -> TelegramLoginState {
        let state = try await panEngine.tgLoginState()
        loginState = state
        if state.stage == "done" {
            status = try await panEngine.tgStatus()
            if status.loggedIn {
                loginState = nil
            }
        }
        return state
    }

    func sendPhoneCode(phone: String) async throws {
        loginState = try await panEngine.tgSendCode(phone: phone.trimmingCharacters(in: .whitespacesAndNewlines))
        errorMessage = nil
    }

    func resendCode() async throws {
        loginState = try await panEngine.tgResendCode()
        errorMessage = nil
    }

    func submitCode(_ code: String) async throws {
        let nextStatus = try await panEngine.tgSignIn(code: code.trimmingCharacters(in: .whitespacesAndNewlines))
        status = nextStatus
        if nextStatus.loggedIn {
            loginState = nil
        } else if nextStatus.loginStage == "password" {
            loginState = try? await panEngine.tgLoginState()
        }
    }

    func submitPassword(_ password: String) async throws {
        let nextStatus = try await panEngine.tgPassword(password)
        status = nextStatus
        if nextStatus.loggedIn {
            loginState = nil
        }
    }

    func cancelLogin() async {
        await panEngine.tgCancelLogin()
        loginState = nil
    }

    func logout() async throws {
        stopScan()
        if let sid = activeChannel?.sessionID, !sid.isEmpty {
            await panEngine.tgClose(sessionID: sid)
        }
        try await panEngine.tgLogout()
        status = try await panEngine.tgStatus()
        dialogs = []
        activeChannel = nil
        itemsByKind.removeAll()
        scanResultByKind.removeAll()
        selectedItemIDs.removeAll()
        queuedItemIDs.removeAll()
    }

    // MARK: - Dialogs & Channel Opening

    func loadDialogs() async throws {
        isLoading = true
        defer { isLoading = false }
        var fetched = try await panEngine.tgDialogs()
        // Ensure Saved Messages (`tg://saved`) is always accessible at top if not already included.
        if !fetched.contains(where: { $0.url == Self.savedMessagesURL || $0.kind == "saved" }) {
            fetched.insert(
                TelegramDialog(id: "saved", url: Self.savedMessagesURL, kind: "saved", title: "收藏夹"),
                at: 0
            )
        }
        dialogs = fetched
        errorMessage = nil
    }

    func submitLinkInput(_ rawText: String? = nil) async throws {
        let text = (rawText ?? linkInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        if text == Self.savedMessagesURL {
            try await openChannel(url: Self.savedMessagesURL)
            if rawText == nil { linkInput = "" }
            return
        }

        let detected = await panEngine.tgDetect(text: text)
        let targetURL = detected.first?.url ?? text
        try await openChannel(url: targetURL)
        if rawText == nil { linkInput = "" }
    }

    func openChannel(url: String) async throws {
        stopScan()
        if let oldSID = activeChannel?.sessionID, !oldSID.isEmpty {
            await panEngine.tgClose(sessionID: oldSID)
        }

        isLoading = true
        defer { isLoading = false }
        let opened = try await panEngine.tgOpen(url: url)
        activeChannel = opened
        selectedItemIDs.removeAll()
        queuedItemIDs.removeAll()
        itemsByKind.removeAll()
        scanResultByKind.removeAll()
        filterText = ""
        errorMessage = nil

        if !opened.postItems.isEmpty {
            itemsByKind[.post] = opened.postItems
            scanResultByKind[.post] = TelegramScanResult(
                items: opened.postItems,
                loaded: opened.postItems.count,
                total: opened.postItems.count,
                done: true
            )
            selectedItemIDs = Set(opened.postItems.map(\.id))
            selectedKind = .post
        } else {
            selectedKind = TelegramMediaKind.scanKinds.first { (opened.counts[$0.rawValue] ?? 0) > 0 } ?? .video
        }
    }

    func closeChannel() async {
        stopScan()
        if let sid = activeChannel?.sessionID, !sid.isEmpty {
            await panEngine.tgClose(sessionID: sid)
        }
        activeChannel = nil
        itemsByKind.removeAll()
        scanResultByKind.removeAll()
        selectedItemIDs.removeAll()
        queuedItemIDs.removeAll()
        filterText = ""
    }

    // MARK: - Category Switching, Scanning & Selection

    func switchKind(_ kind: TelegramMediaKind, animation: Animation? = nil) async {
        guard kind != selectedKind else { return }
        stopScan()
        if let animation {
            withAnimation(animation) {
                selectedKind = kind
            }
        } else {
            selectedKind = kind
        }
        guard kind != .post, scanResultByKind[kind] == nil else { return }
        startScan(kind: kind, limit: 100)
    }

    func startScan(kind: TelegramMediaKind, limit: Int = 100) {
        guard kind != .post, activeChannel != nil else { return }
        stopScan()
        activeScanTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.scan(kind: kind, limit: limit)
            } catch {
                guard !Task.isCancelled else { return } // stopped by the user
                self.errorMessage = "扫描失败：\(error.localizedDescription)"
            }
        }
    }

    func scan(kind: TelegramMediaKind, limit: Int = 100) async throws {
        guard let sessionID = activeChannel?.sessionID, kind != .post else { return }
        scanSequence += 1
        let sequence = scanSequence
        isScanning = true
        scanProgressNote = "正在扫描\(kind.displayName)…"
        defer {
            if sequence == scanSequence { // a stopped scan can end after the next one has started
                isScanning = false
                scanProgressNote = ""
            }
        }
        // A stopped scan still returns what it has read. Keep it: the next scan goes on behind it.
        let result = try await panEngine.tgScan(sessionID: sessionID, kind: kind, limit: limit)
        guard activeChannel?.sessionID == sessionID else { return }

        var merged = itemsByKind[kind] ?? []
        var existingIDs = Set(merged.map(\.id))
        for item in result.items where existingIDs.insert(item.id).inserted {
            merged.append(item)
        }
        itemsByKind[kind] = merged
        scanResultByKind[kind] = result
    }

    func stopScan() {
        activeScanTask?.cancel()
        activeScanTask = nil
        isScanning = false
        scanProgressNote = ""
    }

    func toggleSelection(itemID: String) {
        if selectedItemIDs.contains(itemID) {
            selectedItemIDs.remove(itemID)
        } else {
            selectedItemIDs.insert(itemID)
        }
    }

    func selectAllVisible() {
        for item in visibleItems {
            selectedItemIDs.insert(item.id)
        }
    }

    func deselectAllVisible() {
        for item in visibleItems {
            selectedItemIDs.remove(item.id)
        }
    }

    func enqueueSelected(saveDir: String = "") async throws -> PanAddTasksResult? {
        guard let sessionID = activeChannel?.sessionID, !selectedItemIDs.isEmpty else { return nil }
        isAddingTasks = true
        defer { isAddingTasks = false }
        let ids = Array(selectedItemIDs)
        let result = try await panEngine.tgDownload(sessionID: sessionID, ids: ids, saveDir: saveDir)
        queuedItemIDs.formUnion(ids)
        selectedItemIDs.removeAll()
        return result
    }

    static func formatMemberCount(_ count: Int) -> String {
        guard count > 0 else { return "" }
        if count >= 10_000 {
            let wan = Double(count) / 10_000.0
            let formatted = String(format: "%.1f", wan).replacingOccurrences(of: ".0", with: "")
            return "\(formatted) 万成员"
        }
        return "\(count) 位成员"
    }
}
