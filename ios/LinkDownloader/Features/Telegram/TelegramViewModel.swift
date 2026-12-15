import Foundation
import Observation
import PanKit

/// ViewModel contract for `TelegramView` (owned and completed by WO-06).
@Observable
@MainActor
final class TelegramViewModel {
    private let panEngine: any PanEngine

    var status: TelegramStatus = TelegramStatus()
    var loginState: TelegramLoginState?
    var dialogs: [TelegramDialog] = []
    var activeChannel: TelegramOpenResult?
    var selectedKind: TelegramMediaKind = .video
    var itemsByKind: [TelegramMediaKind: [TelegramMediaItem]] = [:]
    var selectedItemIDs: Set<String> = []
    var filterText: String = ""
    var isLoading: Bool = false
    var isScanning: Bool = false
    var errorMessage: String?

    init(panEngine: any PanEngine = FakePanEngine()) {
        self.panEngine = panEngine
    }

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

    func refreshStatus() async {
        do {
            status = try await panEngine.tgStatus()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveAPICredentials(apiID: Int, apiHash: String) async throws {
        status = try await panEngine.tgSetAPI(apiID: apiID, apiHash: apiHash)
    }

    func startQRLogin() async throws {
        loginState = try await panEngine.tgLoginQR()
    }

    func sendPhoneCode(phone: String) async throws {
        loginState = try await panEngine.tgSendCode(phone: phone)
    }

    func submitCode(_ code: String) async throws {
        status = try await panEngine.tgSignIn(code: code)
        if status.loggedIn { loginState = nil }
    }

    func submitPassword(_ password: String) async throws {
        status = try await panEngine.tgPassword(password)
        if status.loggedIn { loginState = nil }
    }

    func logout() async throws {
        try await panEngine.tgLogout()
        status = try await panEngine.tgStatus()
        dialogs = []
        activeChannel = nil
    }

    func loadDialogs() async throws {
        isLoading = true
        defer { isLoading = false }
        dialogs = try await panEngine.tgDialogs()
    }

    func openChannel(url: String) async throws {
        isLoading = true
        defer { isLoading = false }
        let opened = try await panEngine.tgOpen(url: url)
        activeChannel = opened
        selectedItemIDs.removeAll()
        itemsByKind.removeAll()
        if !opened.postItems.isEmpty {
            itemsByKind[.post] = opened.postItems
            selectedKind = .post
        }
    }

    func scan(kind: TelegramMediaKind, limit: Int = 100) async throws {
        guard let sessionID = activeChannel?.sessionID else { return }
        isScanning = true
        defer { isScanning = false }
        let result = try await panEngine.tgScan(sessionID: sessionID, kind: kind, limit: limit)
        itemsByKind[kind] = result.items
    }

    func enqueueSelected(saveDir: String = "") async throws -> PanAddTasksResult? {
        guard let sessionID = activeChannel?.sessionID, !selectedItemIDs.isEmpty else { return nil }
        return try await panEngine.tgDownload(sessionID: sessionID, ids: Array(selectedItemIDs), saveDir: saveDir)
    }
}
