import CoreKit
import Foundation
import Observation
import PanKit

/// Interactive share browsing state for one Pan share link.
@Observable
@MainActor
final class PanShareSessionModel: Identifiable {
    let id: String
    let link: PanLink
    var sessionID: String = ""
    var title: String
    var entries: [PanShareEntry] = []
    var selectedEntryIDs: Set<String> = []
    var needPassword: Bool = false
    var passwordLabel: String = "提取码"
    var wrongPassword: Bool = false
    var passwordInput: String = ""
    var downloadNote: String = ""
    var stageNote: PanStageNote = PanStageNote()
    var searchQuery: String = ""
    var isLoading: Bool = false
    var errorMessage: String?

    init(id: String = UUID().uuidString, link: PanLink) {
        self.id = id
        self.link = link
        self.title = link.url
        self.passwordInput = link.pwd
    }
}

/// ViewModel contract for `PanView` (owned and completed by WO-06).
@Observable
@MainActor
final class PanViewModel {
    private let panEngine: any PanEngine
    private let library: any Library

    var shares: [PanShareSessionModel] = []
    var accounts: [PanAccount] = []
    var activeQRLogin: (provider: PanProvider, qr: PanQRLogin)?
    var activeCaptcha: PanCaptchaChallenge?
    var isRefreshingAccounts: Bool = false
    var errorMessage: String?

    init(
        panEngine: any PanEngine = FakePanEngine(),
        library: any Library = FakeLibrary()
    ) {
        self.panEngine = panEngine
        self.library = library
    }

    func refreshAccounts(force: Bool = false) async {
        isRefreshingAccounts = true
        defer { isRefreshingAccounts = false }
        do {
            accounts = try await panEngine.accounts()
            if force {
                for account in accounts where account.loggedIn {
                    _ = try? await panEngine.refreshAccount(provider: account.provider, force: true)
                }
                accounts = try await panEngine.accounts()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openShare(link: PanLink, password: String? = nil) async {
        let model = PanShareSessionModel(link: link)
        model.isLoading = true
        shares.insert(model, at: 0)
        await loadShare(model: model, password: password)
    }

    func submitPassword(shareID: String, password: String) async {
        guard let model = shares.first(where: { $0.id == shareID }) else { return }
        model.passwordInput = password
        model.isLoading = true
        await loadShare(model: model, password: password)
    }

    func enqueueSelected(shareID: String, saveDir: String = "") async throws -> PanAddTasksResult? {
        guard let model = shares.first(where: { $0.id == shareID }), !model.sessionID.isEmpty else { return nil }
        let chosen = model.entries.filter { model.selectedEntryIDs.contains($0.id) }
        return try await panEngine.addShareTasks(sessionID: model.sessionID, entries: chosen, saveDir: saveDir)
    }

    func closeShare(shareID: String) async {
        guard let idx = shares.firstIndex(where: { $0.id == shareID }) else { return }
        let sid = shares[idx].sessionID
        shares.remove(at: idx)
        if !sid.isEmpty {
            await panEngine.closeShare(sessionID: sid)
        }
    }

    func startQRLogin(provider: PanProvider) async throws {
        let qr = try await panEngine.startQRLogin(provider: provider)
        activeQRLogin = (provider, qr)
    }

    func pollQRLogin() async throws -> PanQRPollResult? {
        guard let active = activeQRLogin else { return nil }
        let res = try await panEngine.pollQRLogin(provider: active.provider, qrID: active.qr.id)
        if res.status == .confirmed {
            activeQRLogin = nil
            await refreshAccounts()
        }
        return res
    }

    func submitCaptcha(code: String) async throws {
        guard let captcha = activeCaptcha else { return }
        try await panEngine.submitCaptcha(id: captcha.id, code: code)
        activeCaptcha = nil
    }

    private func loadShare(model: PanShareSessionModel, password: String?) async {
        defer { model.isLoading = false }
        do {
            let result = try await panEngine.openShare(link: model.link, password: password)
            model.needPassword = result.needPassword
            model.passwordLabel = result.passwordLabel
            model.wrongPassword = result.wrongPassword
            model.sessionID = result.sessionID
            model.title = result.title.isEmpty ? model.link.url : result.title
            model.entries = result.entries
            model.selectedEntryIDs = Set(result.entries.map(\.id))
            model.downloadNote = result.downloadNote
            model.errorMessage = nil
            if !result.needPassword {
                _ = try? await library.addParseRecord(
                    kind: .pan,
                    parseKey: "pan:\(model.link.provider.rawValue):\(model.link.id)",
                    title: model.title,
                    platform: result.providerName,
                    uploader: "",
                    sourceURL: model.link.url,
                    summaryInfo: "\(result.entries.count) 项",
                    count: result.entries.count,
                    sizeBytes: 0
                )
            }
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}
