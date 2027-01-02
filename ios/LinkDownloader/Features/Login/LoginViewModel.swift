import CoreKit
import Foundation
import Observation
import Photos

/// How often in a row a login check may fail before it gives up. One lost request says nothing about the login: the user is
/// usually in the other app at that moment. The wait between checks makes this several minutes; sleep doesn't count.
let maxFailedLoginChecks = 100

/// ViewModel contract for `LoginView` (owned and completed by WO-07).
@Observable
@MainActor
final class LoginViewModel {
    private let authService: any AuthService
    /// Signs out in the browser inside the app, which keeps its own cookies.
    private let clearBrowserLogins: @MainActor (BrowserLoginScope) async -> Void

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

    // Extended UI state for B站 QR sheet, per-site tests, and custom website login.
    var isBiliQRPresented: Bool = false
    var isBiliQRPolling: Bool = false
    var isStartingBiliQR: Bool = false
    var isSavingQRToPhotos: Bool = false
    var testingSite: String?
    var customSiteInput: String = ""
    var clearExistingWebCookiesOnOpen: Bool = false

    @ObservationIgnored nonisolated(unsafe) private var biliQRPollTask: Task<Void, Never>?

    init(
        authService: any AuthService = FakeAuthService(),
        clearBrowserLogins: @escaping @MainActor (BrowserLoginScope) async -> Void = { await $0.clearAppBrowser() }
    ) {
        self.authService = authService
        self.clearBrowserLogins = clearBrowserLogins
    }

    deinit {
        biliQRPollTask?.cancel()
    }

    /// Presets shown in the website login section (Bilibili has its own dedicated card).
    var websitePresets: [WebLoginSitePreset] {
        Self.sitePresets.filter { $0.site != "bilibili.com" }
    }

    nonisolated static let fanqiePreset = WebLoginSitePreset(
        site: "fanqienovel.com",
        displayName: "番茄小说",
        loginURL: URL(string: "https://fanqienovel.com/")!
    )
    nonisolated static let fanqieShelfURL = URL(string: "https://fanqienovel.com/bookshelf")!

    nonisolated static let kuaishouPreset = WebLoginSitePreset(
        site: "kuaishou.com",
        displayName: "快手",
        loginURL: URL(string: "https://www.kuaishou.com/")!
    )

    nonisolated static let sitePresets = WebLoginSitePreset.presets + [fanqiePreset, kuaishouPreset]

    /// Sites whose login only works on their computer page.
    nonisolated static func usesDesktopPage(_ site: String) -> Bool {
        [fanqiePreset.site, kuaishouPreset.site, "douyin.com"].contains(site)
    }

    /// A human check opens the kind of page that asked for it: the share pages of Douyin and Kuaishou are mobile ones.
    nonisolated static func usesDesktopPage(_ site: String, verifying page: URL?) -> Bool {
        usesDesktopPage(site) && (page == nil || site == fanqiePreset.site || page?.host?.hasPrefix("www.") == true)
    }

    /// Where a site keeps the numbers that it gives to visitors, as in SITES in app/human_check.py.
    nonisolated static func humanCheckDomains(for site: String) -> [String] {
        switch site {
        case "douyin.com": return ["douyin.com", "iesdouyin.com", "snssdk.com"]
        case "kuaishou.com": return ["kuaishou.com", "gifshow.com", "chenzhongtech.com", "kuaishouapp.com"]
        default: return [site]
        }
    }

    /// Sites where the shared code asks the site about the login before it saves anything.
    nonisolated static func isVerifiedBeforeSaving(_ site: String) -> Bool {
        site == fanqiePreset.site
    }

    /// Mobile H5 login preset for Bilibili SMS / password web login.
    static let bilibiliWebPreset = WebLoginSitePreset(
        site: "bilibili.com",
        displayName: "B站",
        loginURL: URL(string: "https://passport.bilibili.com/h5-app/passport/login?gourl=https%3A%2F%2Fm.bilibili.com%2F")!
    )

    func reload() async {
        isLoading = true
        defer { isLoading = false }
        biliAccount = await authService.biliStatus()
        cookieSites = await authService.cookieSites()
    }

    func startBiliQR(outputPNGURL: URL) async {
        isStartingBiliQR = true
        defer { isStartingBiliQR = false }
        do {
            biliQRImageURL = try await authService.startBiliQR(outputPNGURL: outputPNGURL)
            biliQRPollStatus = QRLoginPollStatus(state: .waiting, message: "等待扫码…")
            errorMessage = nil
        } catch {
            biliQRPollStatus = QRLoginPollStatus(state: .error, message: error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    func startBiliQRWithTempFile() async {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bili_qr_\(UUID().uuidString).png")
        await startBiliQR(outputPNGURL: outputURL)
    }

    func pollBiliQR() async -> QRLoginPollStatus {
        let status = await authService.pollBiliQR()
        // Python can't be interrupted: an answer after the stop belongs to an old code. A login it brought is real, though.
        if Task.isCancelled, status.state != .success { return status }
        biliQRPollStatus = status
        if status.state == .success {
            if let acc = status.account {
                biliAccount = acc
            } else {
                biliAccount = await authService.biliStatus()
            }
            statusMessage = biliAccount.name.isEmpty
                ? "B站登录成功"
                : "B站登录成功：\(biliAccount.name)"
        }
        return status
    }

    /// Starts periodic polling for Bilibili TV QR login until success, expiry, lasting errors, or cancellation.
    func startBiliQRPolling(intervalNanoseconds: UInt64 = 1_500_000_000) {
        stopBiliQRPolling()
        isBiliQRPolling = true
        biliQRPollTask = Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    self?.isBiliQRPolling = false
                }
            }
            var failures = 0
            while !Task.isCancelled, failures < maxFailedLoginChecks {
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
                guard !Task.isCancelled, let self else { break }
                let status = await self.pollBiliQR()
                switch status.state {
                case .success, .expired:
                    return
                case .waiting, .scanned:
                    failures = 0
                case .error:
                    failures += 1
                }
            }
        }
    }

    func stopBiliQRPolling() {
        biliQRPollTask?.cancel()
        biliQRPollTask = nil
        isBiliQRPolling = false
    }

    func saveBiliQRToPhotos() async -> Bool {
        guard let url = biliQRImageURL else {
            errorMessage = "二维码尚未生成"
            return false
        }
        isSavingQRToPhotos = true
        defer { isSavingQRToPhotos = false }

        let authStatus = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard authStatus == .authorized || authStatus == .limited else {
            errorMessage = "未获得相册写入权限，可直接截屏后用 B站 App 扫一扫"
            return false
        }

        do {
            try await Task.detached(priority: .userInitiated) {
                let data = try Data(contentsOf: url)
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, data: data, options: nil)
                }
            }.value
            statusMessage = "二维码已保存到相册，可打开 B站 App「扫一扫 → 相册」扫码"
            errorMessage = nil
            return true
        } catch {
            errorMessage = "保存二维码失败，可直接截屏后扫码"
            return false
        }
    }

    func saveBiliWebCookies(_ cookieHeader: String) async throws {
        let updated = try await authService.saveBiliCookies(cookieHeader: cookieHeader)
        biliAccount = updated
        if updated.loggedIn {
            statusMessage = updated.name.isEmpty ? "B站登录信息已加密保存" : "已登录 B站：\(updated.name)"
            errorMessage = nil
        } else if let err = updated.errorMessage, !err.isEmpty {
            errorMessage = err
        }
    }

    func logoutBili() async {
        stopBiliQRPolling()
        await clearBrowserLogins(.only(Self.browserDomains(for: "bilibili.com")))
        biliAccount = await authService.logoutBili()
        biliQRImageURL = nil
        biliQRPollStatus = nil
        statusMessage = "已退出 B站登录"
        errorMessage = nil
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

    /// For sites that are asked about the login before it is saved, so no second check is needed.
    func saveVerifiedCookies(for preset: WebLoginSitePreset, cookiesByDomain: [String: [String: String]]) async throws {
        try await saveSiteCookies(site: preset.site, cookiesByDomain: cookiesByDomain)
        loginCheckResults[preset.site] = LoginCheckResult(state: .ok, text: "登录有效", offline: false)
        statusMessage = "\(preset.displayName) 登录成功，登录信息已加密保存"
        errorMessage = nil
    }

    func clearCookies(site: String? = nil) async throws {
        // Otherwise the next web login finds the old session, saves it again and closes by itself.
        if let site, !site.isEmpty {
            await clearBrowserLogins(.only(Self.browserDomains(for: site)))
        } else {
            await clearBrowserLogins(.allExcept(Self.browserDomains(for: "bilibili.com"))) // it has its own log out button
        }
        cookieSites = try await authService.clearCookies(site: site)
        if let site, !site.isEmpty {
            loginCheckResults.removeValue(forKey: site)
        } else {
            loginCheckResults.removeAll()
        }
    }

    func clearCookiesAndUpdateStatus(site: String? = nil) async {
        do {
            try await clearCookies(site: site)
            statusMessage = site == nil ? "已清除全部网站登录信息" : "已清除 \(site!) 的登录信息"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func checkAllLogins(force: Bool = false) async {
        isCheckingLogins = true
        defer { isCheckingLogins = false }
        loginCheckResults = await authService.checkAllLogins(force: force)
        let okCount = loginCheckResults.values.filter { $0.state == .ok }.count
        let badCount = loginCheckResults.values.filter { $0.state == .bad }.count
        if !loginCheckResults.isEmpty {
            statusMessage = "检查完成：\(okCount) 个有效\(badCount > 0 ? "，\(badCount) 个已失效" : "")"
        }
    }

    func testLogin(site: String) async -> LoginCheckResult {
        testingSite = site
        defer {
            if testingSite == site {
                testingSite = nil
            }
        }
        let result = await authService.testLogin(site: site)
        loginCheckResults[site] = result
        return result
    }

    func openWebLogin(for preset: WebLoginSitePreset, clearExistingCookies: Bool = false) {
        clearExistingWebCookiesOnOpen = clearExistingCookies
        activeWebLoginSite = preset
    }

    func openCustomWebLogin() {
        guard let preset = Self.customWebLoginPreset(from: customSiteInput) else {
            errorMessage = "请输入有效的网址或域名，例如 vimeo.com"
            return
        }
        errorMessage = nil
        customSiteInput = ""
        openWebLogin(for: preset, clearExistingCookies: false)
    }

    // MARK: - Pure Cookie & Domain Helpers (Unit-Testable)

    /// Returns all domains whose cookies should be collected for a given site key.
    nonisolated static func domains(for site: String) -> [String] {
        let normalized = site.lowercased()
        switch normalized {
        case "x.com", "twitter.com":
            return ["x.com", "twitter.com"]
        case "bilibili.com":
            return ["bilibili.com"]
        default:
            return [normalized]
        }
    }

    /// Every domain that keeps a site's login in the browser, as in SITES in app/login_check.py.
    nonisolated static func browserDomains(for site: String) -> [String] {
        switch site.lowercased() {
        case "weibo.com":
            return ["weibo.com", "weibo.cn", "sina.com.cn"]
        case "youtube.com", "youtube":
            return ["youtube.com", "google.com"]
        default:
            return domains(for: site)
        }
    }

    /// True for endings such as "com.br" that many sites share. A key like that would hand one site's cookies to all others.
    nonisolated static func isSharedEnding(_ domain: String) -> Bool {
        let parts = domain.split(separator: ".")
        let kinds: Set<Substring> = ["ac", "co", "com", "edu", "go", "gob", "gov", "mil", "ne", "net", "nom", "or", "org"]
        return parts.count == 2 && parts[1].count == 2 && kinds.contains(parts[0])
    }

    /// The site whose cookies a web login saves or clears. WebKit knows every shared ending and names its records by the
    /// real site ("example.me.uk", never "me.uk"). Nil when it has nothing for a typed address: better than guessing.
    nonisolated static func browserSite(for preset: WebLoginSitePreset, in browserSites: [String]) -> String? {
        if sitePresets.contains(where: { $0.site == preset.site }) { return preset.site }
        guard let host = preset.loginURL.host?.lowercased() else { return nil }
        return browserSites.first { host == $0 || host.hasSuffix(".\($0)") }
    }

    /// Cookie names whose presence indicates a completed login for auto-detection.
    nonisolated static func keyCookieNames(for site: String) -> [String] {
        switch site.lowercased() {
        case "bilibili.com":
            return ["SESSDATA"]
        case "x.com", "twitter.com":
            return ["auth_token"]
        case "tiktok.com":
            return ["sessionid"]
        case "instagram.com":
            return ["sessionid"]
        case "vimeo.com":
            return ["vimeo"]
        case "tencent.com":
            return ["hy_token"]
        case "xiaohongshu.com":
            return ["web_session"]
        case "weibo.com":
            return ["SUB"]
        case "douyin.com":
            return ["sessionid"]
        case "kuaishou.com":
            return ["kuaishou.server.webday7_st", "kuaishou.server.web_st"]
        case "fanqienovel.com":
            return ["sessionid", "sessionid_ss"]
        default:
            return []
        }
    }

    /// Groups matching `HTTPCookie` instances by canonical domain for `AuthService.saveSiteCookies`.
    nonisolated static func filterAndGroupCookies(
        _ cookies: [HTTPCookie],
        forDomains domains: [String]
    ) -> [String: [String: String]] {
        let lowerDomains = domains.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            .filter { !$0.isEmpty }
        guard !lowerDomains.isEmpty else { return [:] }

        var grouped: [String: [String: String]] = [:]
        for cookie in cookies {
            let cookieDomain = cookie.domain
                .lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !cookieDomain.isEmpty, !cookie.name.isEmpty else { continue }
            guard let matched = lowerDomains.first(where: {
                cookieDomain == $0 || cookieDomain.hasSuffix(".\($0)")
            }) else {
                continue
            }
            grouped[matched, default: [:]][cookie.name] = cookie.value
        }
        return grouped
    }

    /// Returns true if grouped cookies contain at least one required key cookie for the site.
    nonisolated static func hasKeyLoginCookie(
        in cookiesByDomain: [String: [String: String]],
        site: String
    ) -> Bool {
        !keyLoginValues(in: cookiesByDomain, site: site).isEmpty
    }

    nonisolated static func keyLoginValues(in cookiesByDomain: [String: [String: String]], site: String) -> Set<String> {
        let names = keyCookieNames(for: site)
        return Set(cookiesByDomain.values.flatMap { pairs in names.compactMap { pairs[$0] } }.filter { !$0.isEmpty })
    }

    /// Extracts a `Cookie` HTTP header string for Bilibili if `SESSDATA` is present.
    nonisolated static func buildBiliCookieHeader(from cookies: [HTTPCookie]) -> String? {
        let grouped = filterAndGroupCookies(cookies, forDomains: ["bilibili.com"])
        guard let pairs = grouped["bilibili.com"],
              let sessdata = pairs["SESSDATA"],
              !sessdata.isEmpty else {
            return nil
        }
        return pairs
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    /// Parses user-entered domain or URL into a `WebLoginSitePreset`.
    nonisolated static func customWebLoginPreset(from rawInput: String) -> WebLoginSitePreset? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }
        let urlString = trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://")
            ? trimmed
            : "https://\(trimmed)"
        guard let url = URL(string: urlString),
              let host = url.host?.lowercased(),
              host.contains(".") else {
            return nil
        }

        if let existing = sitePresets.first(where: { preset in
            domains(for: preset.site).contains { host == $0 || host.hasSuffix(".\($0)") }
        }) {
            return existing
        }

        let parts = host.split(separator: ".").map(String.init)
        guard parts.count >= 2 else { return nil }
        let lastTwo = parts.suffix(2).joined(separator: ".")
        let siteKey: String
        if isSharedEnding(lastTwo) {
            guard parts.count >= 3 else { return nil }
            siteKey = parts.suffix(3).joined(separator: ".")
        } else {
            siteKey = lastTwo
        }
        return WebLoginSitePreset(site: siteKey, displayName: siteKey, loginURL: url)
    }
}

/// Which websites to sign out of in the browser inside the app.
enum BrowserLoginScope: Equatable, Sendable {
    case only([String])
    case allExcept([String])

    func contains(_ domain: String) -> Bool {
        let domain = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        func belongs(to sites: [String]) -> Bool {
            sites.contains { domain == $0 || domain.hasSuffix(".\($0)") }
        }
        switch self {
        case .only(let sites): return belongs(to: sites)
        case .allExcept(let sites): return !belongs(to: sites)
        }
    }
}
