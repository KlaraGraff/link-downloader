import CoreKit
import Foundation
import Observation

/// ViewModel contract for `LoginView` (owned and completed by WO-07).
@Observable
@MainActor
final class LoginViewModel {
    private let authService: any AuthService

    var biliAccount: BiliAccountStatus = BiliAccountStatus()
    var biliQRImageURL: URL?
    var biliQRPollStatus: QRLoginPollStatus?
    var cookieSites: [CookieSiteStatus] = []
    var loginCheckResults: [String: LoginCheckResult] = [:]
    var activeWebLoginSite: WebLoginSitePreset?
    var isLoading: Bool = false
    var isCheckingLogins: Bool = false
    var statusMessage: String?
    var errorMessage: String?

    init(authService: any AuthService = FakeAuthService()) {
        self.authService = authService
    }

    func reload() async {
        isLoading = true
        defer { isLoading = false }
        biliAccount = await authService.biliStatus()
        cookieSites = await authService.cookieSites()
    }

    func startBiliQR(outputPNGURL: URL) async {
        do {
            biliQRImageURL = try await authService.startBiliQR(outputPNGURL: outputPNGURL)
            biliQRPollStatus = QRLoginPollStatus(state: .waiting, message: "等待扫码")
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func pollBiliQR() async -> QRLoginPollStatus {
        let status = await authService.pollBiliQR()
        biliQRPollStatus = status
        if status.state == .success, let acc = status.account {
            biliAccount = acc
        }
        return status
    }

    func saveBiliWebCookies(_ cookieHeader: String) async throws {
        biliAccount = try await authService.saveBiliCookies(cookieHeader: cookieHeader)
    }

    func logoutBili() async {
        biliAccount = await authService.logoutBili()
    }

    func importCookiesFile(at url: URL) async {
        do {
            let imported = try await authService.importCookiesFile(at: url)
            cookieSites = await authService.cookieSites()
            statusMessage = imported.isEmpty ? "未导入新的网站登录信息" : "已导入：\(imported.joined(separator: "、"))"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveSiteCookies(site: String, cookiesByDomain: [String: [String: String]]) async throws {
        cookieSites = try await authService.saveSiteCookies(site: site, cookiesByDomain: cookiesByDomain)
    }

    func clearCookies(site: String? = nil) async throws {
        cookieSites = try await authService.clearCookies(site: site)
    }

    func checkAllLogins(force: Bool = false) async {
        isCheckingLogins = true
        defer { isCheckingLogins = false }
        loginCheckResults = await authService.checkAllLogins(force: force)
    }

    func testLogin(site: String) async -> LoginCheckResult {
        let result = await authService.testLogin(site: site)
        loginCheckResults[site] = result
        return result
    }
}
