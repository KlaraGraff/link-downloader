import CoreImage
import CoreKit
import PanKit
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import LinkDownloader

// MARK: - Test Doubles

private actor MockAuthService: AuthService {
    var biliState: BiliAccountStatus
    var pollSequence: [QRLoginPollStatus]
    var pollCallCount = 0
    var sites: [CookieSiteStatus]
    var checkAllResults: [String: LoginCheckResult]
    var testResults: [String: LoginCheckResult]

    init(
        biliState: BiliAccountStatus = BiliAccountStatus(loggedIn: false),
        pollSequence: [QRLoginPollStatus] = [],
        sites: [CookieSiteStatus] = [],
        checkAllResults: [String: LoginCheckResult] = [:],
        testResults: [String: LoginCheckResult] = [:]
    ) {
        self.biliState = biliState
        self.pollSequence = pollSequence
        self.sites = sites
        self.checkAllResults = checkAllResults
        self.testResults = testResults
    }

    func biliStatus() async -> BiliAccountStatus { biliState }

    func startBiliQR(outputPNGURL: URL) async throws -> URL {
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: outputPNGURL)
        return outputPNGURL
    }

    func pollBiliQR() async -> QRLoginPollStatus {
        defer { pollCallCount += 1 }
        guard !pollSequence.isEmpty else {
            return QRLoginPollStatus(state: .waiting, message: "等待扫码")
        }
        let idx = min(pollCallCount, pollSequence.count - 1)
        let status = pollSequence[idx]
        if status.state == .success, let acc = status.account {
            biliState = acc
        }
        return status
    }

    func saveBiliCookies(cookieHeader: String) async throws -> BiliAccountStatus {
        let ok = cookieHeader.contains("SESSDATA=")
        biliState = BiliAccountStatus(
            loggedIn: ok,
            name: ok ? "测试UP主" : "",
            isVIP: ok,
            vipLabel: ok ? "年度大会员" : "",
            errorMessage: ok ? nil : "缺少 SESSDATA"
        )
        return biliState
    }

    func logoutBili() async -> BiliAccountStatus {
        biliState = BiliAccountStatus(loggedIn: false)
        return biliState
    }

    func cookieSites() async -> [CookieSiteStatus] { sites }

    func importCookiesFile(at fileURL: URL) async throws -> [String] {
        let imported = CookieSiteStatus(site: "youtube.com", displayName: "YouTube", cookieCount: 18, ageDays: 0)
        sites.removeAll { $0.site == imported.site }
        sites.append(imported)
        return ["YouTube"]
    }

    func saveSiteCookies(site: String, cookiesByDomain: [String: [String: String]]) async throws -> [CookieSiteStatus] {
        let count = cookiesByDomain.values.reduce(0) { $0 + $1.count }
        sites.removeAll { $0.site == site }
        sites.append(CookieSiteStatus(site: site, displayName: site, cookieCount: count, ageDays: 0))
        return sites
    }

    func clearCookies(site: String?) async throws -> [CookieSiteStatus] {
        if let site, !site.isEmpty {
            sites.removeAll { $0.site == site }
        } else {
            sites.removeAll()
        }
        return sites
    }

    func checkAllLogins(force: Bool) async -> [String: LoginCheckResult] {
        checkAllResults
    }

    func testLogin(site: String) async -> LoginCheckResult {
        testResults[site] ?? LoginCheckResult(state: .saved, text: "已保存")
    }
}

private actor MockPythonRuntime: PythonRuntime {
    var appliedPreferences: [AppPreferences] = []
    var appliedProxies: [String] = []
    var startCount = 0
    var preloadCount = 0

    func start() async throws {
        startCount += 1
    }

    func preload() async throws -> RuntimeDiagnostics {
        preloadCount += 1
        return RuntimeDiagnostics(
            pythonVersion: "3.13.3",
            ytdlpVersion: "2026.12.12",
            extractorCount: 1842,
            preloadDurationMs: 412,
            isReady: true,
            coreOverrideActive: false
        )
    }

    func call(function: String, argsJSON: String) async throws -> String {
        "{\"ok\":true}"
    }

    func applyPreferences(_ prefs: AppPreferences) async {
        appliedPreferences.append(prefs)
    }

    func setProxy(_ proxy: String) async {
        appliedProxies.append(proxy)
    }

    func diagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(
            pythonVersion: "3.13.3",
            ytdlpVersion: "2026.12.12",
            extractorCount: preloadCount > 0 ? 1842 : 0,
            preloadDurationMs: preloadCount > 0 ? 412 : 0,
            isReady: startCount > 0
        )
    }
}

private actor MockCoreUpdateService: CoreUpdateService {
    var currentInfo = CoreUpdateInfo(currentVersion: "2026.12.12", bundledVersion: "2026.12.12")
    var checkedChannels: [CoreUpdateChannel] = []
    var resetCalled = false
    var nextRelease = AppReleaseInfo(
        version: "0.2.0",
        pageURL: URL(string: "https://github.com/KlaraGraff/link-downloader/releases/tag/v0.2.0"),
        notes: "修复解析与性能优化",
        sections: [
            AppReleaseNoteSection(title: "修复", items: ["修复解析与性能优化"])
        ],
        publishedAt: "2026-12-15"
    )
    var lastCheckedVersion: String?
    var lastCheckedBuild: String?

    func setNextRelease(_ release: AppReleaseInfo) {
        nextRelease = release
    }

    func info() async -> CoreUpdateInfo { currentInfo }

    func checkLatest(channel: CoreUpdateChannel) async throws -> CoreLatestCheck {
        checkedChannels.append(channel)
        let latest = channel == .nightly ? "2026.12.15.nightly" : "2026.12.14"
        return CoreLatestCheck(latestVersion: latest, hasUpdate: true, isUpToDate: false)
    }

    func installUpdate(
        channel: CoreUpdateChannel,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> CoreUpdateResult {
        onProgress(0.35)
        onProgress(0.80)
        onProgress(1.0)
        let newVersion = channel == .nightly ? "2026.12.15.nightly" : "2026.12.14"
        currentInfo = CoreUpdateInfo(
            currentVersion: "2026.12.12",
            bundledVersion: "2026.12.12",
            downloadedVersion: newVersion,
            isOverrideActive: true
        )
        return CoreUpdateResult(oldVersion: "2026.12.12", newVersion: newVersion, updated: true, pendingRestart: true)
    }

    func resetOverride() async throws {
        resetCalled = true
        currentInfo = CoreUpdateInfo(currentVersion: "2026.12.12", bundledVersion: "2026.12.12")
    }

    func checkAppUpdate(currentVersion: String, buildVersion: String?) async throws -> AppReleaseInfo {
        lastCheckedVersion = currentVersion
        lastCheckedBuild = buildVersion
        return nextRelease
    }
}

private struct MockHelpService: HelpService {
    let result: Result<HelpGuideContent, Error>

    func loadHelpGuide() async throws -> HelpGuideContent {
        try result.get()
    }
}

// MARK: - WO-07 Test Suite

@MainActor
final class LoginSettingsQRHelpTests: XCTestCase {

    // MARK: - Login Tests

    func testLoginBiliQRPollingCompletesAndUpdatesAccount() async {
        let vipAccount = BiliAccountStatus(loggedIn: true, name: "小电视用户", isVIP: true, vipLabel: "大会员")
        let auth = MockAuthService(pollSequence: [
            QRLoginPollStatus(state: .waiting, message: "等待扫码"),
            QRLoginPollStatus(state: .scanned, message: "已扫码"),
            QRLoginPollStatus(state: .success, message: "登录成功", account: vipAccount)
        ])
        let vm = LoginViewModel(authService: auth)

        let qrURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_qr_\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: qrURL) }

        await vm.startBiliQR(outputPNGURL: qrURL)
        XCTAssertEqual(vm.biliQRImageURL, qrURL)
        XCTAssertEqual(vm.biliQRPollStatus?.state, .waiting)

        vm.startBiliQRPolling(intervalNanoseconds: 10_000_000)
        for _ in 0..<40 where !vm.biliAccount.loggedIn {
            try? await Task.sleep(nanoseconds: 15_000_000)
        }

        XCTAssertTrue(vm.biliAccount.loggedIn)
        XCTAssertEqual(vm.biliAccount.name, "小电视用户")
        XCTAssertTrue(vm.biliAccount.isVIP)
        XCTAssertEqual(vm.biliQRPollStatus?.state, .success)

        await vm.logoutBili()
        XCTAssertFalse(vm.biliAccount.loggedIn)
        XCTAssertNil(vm.biliQRImageURL)
    }

    /// Python reports a lost request as "error"; the user is in the Bilibili app at that moment.
    func testLoginBiliQRPollingGoesOnAfterANetworkErrorAndStops() async {
        let lost = QRLoginPollStatus(state: .error, message: "网络抖动")
        let account = BiliAccountStatus(loggedIn: true, name: "小电视用户")
        for (answers, loggedIn) in [([lost, lost, QRLoginPollStatus(state: .success, message: "", account: account)], true),
                                    ([lost, QRLoginPollStatus(state: .expired, message: "")], false)] {
            let auth = MockAuthService(pollSequence: answers)
            let vm = LoginViewModel(authService: auth)
            vm.startBiliQRPolling(intervalNanoseconds: 5_000_000)
            for _ in 0..<100 where vm.isBiliQRPolling {
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
            let asked = await auth.pollCallCount
            XCTAssertFalse(vm.isBiliQRPolling)
            XCTAssertEqual(vm.biliAccount.loggedIn, loggedIn)
            XCTAssertEqual(asked, answers.count)
        }

        // An answer that comes after the stop must not mark a new code as failed.
        let vm = LoginViewModel(authService: MockAuthService(pollSequence: [lost]))
        let late = Task { await vm.pollBiliQR() }
        late.cancel()
        _ = await late.value
        XCTAssertNil(vm.biliQRPollStatus)
    }

    func testLoginCookieExtractionFilteringAndManagement() async throws {
        let xCookie = HTTPCookie(properties: [
            .domain: ".x.com",
            .path: "/",
            .name: "auth_token",
            .value: "secret-x-token"
        ])!
        let twitterCookie = HTTPCookie(properties: [
            .domain: "api.twitter.com",
            .path: "/",
            .name: "ct0",
            .value: "csrf-val"
        ])!
        let unrelatedCookie = HTTPCookie(properties: [
            .domain: ".example.org",
            .path: "/",
            .name: "sid",
            .value: "ignore-me"
        ])!
        let biliCookie = HTTPCookie(properties: [
            .domain: ".bilibili.com",
            .path: "/",
            .name: "SESSDATA",
            .value: "bili-sess-123"
        ])!

        let groupedX = LoginViewModel.filterAndGroupCookies(
            [xCookie, twitterCookie, unrelatedCookie],
            forDomains: LoginViewModel.domains(for: "x.com")
        )
        XCTAssertEqual(groupedX["x.com"]?["auth_token"], "secret-x-token")
        XCTAssertEqual(groupedX["twitter.com"]?["ct0"], "csrf-val")
        XCTAssertNil(groupedX["example.org"])
        XCTAssertTrue(LoginViewModel.hasKeyLoginCookie(in: groupedX, site: "x.com"))

        let biliHeader = LoginViewModel.buildBiliCookieHeader(from: [biliCookie, unrelatedCookie])
        XCTAssertEqual(biliHeader, "SESSDATA=bili-sess-123")
        XCTAssertNil(LoginViewModel.buildBiliCookieHeader(from: [unrelatedCookie]))

        let auth = MockAuthService(
            checkAllResults: [
                "x.com": LoginCheckResult(state: .ok, text: "有效"),
                "youtube.com": LoginCheckResult(state: .bad, text: "已失效")
            ],
            testResults: [
                "x.com": LoginCheckResult(state: .ok, text: "登录有效")
            ]
        )
        let vm = LoginViewModel(authService: auth)

        try await vm.saveSiteCookies(site: "x.com", cookiesByDomain: groupedX)
        XCTAssertEqual(vm.cookieSites.count, 1)
        XCTAssertEqual(vm.cookieSites.first?.cookieCount, 2)

        let fakeFile = FileManager.default.temporaryDirectory.appendingPathComponent("cookies.txt")
        await vm.importCookiesFile(at: fakeFile)
        XCTAssertEqual(vm.cookieSites.count, 2)
        XCTAssertTrue(vm.statusMessage?.contains("YouTube") ?? false)

        await vm.checkAllLogins(force: true)
        XCTAssertEqual(vm.loginCheckResults["x.com"]?.state, .ok)
        XCTAssertEqual(vm.loginCheckResults["youtube.com"]?.state, .bad)

        let tested = await vm.testLogin(site: "x.com")
        XCTAssertEqual(tested.state, .ok)

        try await vm.clearCookies(site: "youtube.com")
        XCTAssertEqual(vm.cookieSites.map(\.site), ["x.com"])
        XCTAssertNil(vm.loginCheckResults["youtube.com"])

        try await vm.clearCookies(site: nil)
        XCTAssertTrue(vm.cookieSites.isEmpty)
        XCTAssertTrue(vm.loginCheckResults.isEmpty)
    }

    /// The browser inside the app has its own cookies. Left there, the next web login saves the old account again.
    func testClearingALoginAlsoSignsOutInTheAppBrowser() async throws {
        var cleared: [BrowserLoginScope] = []
        let vm = LoginViewModel(authService: MockAuthService(), clearBrowserLogins: { cleared.append($0) })
        try await vm.clearCookies(site: "x.com")
        try await vm.clearCookies(site: "weibo.com")
        try await vm.clearCookies(site: nil)
        await vm.logoutBili()
        XCTAssertEqual(cleared, [
            .only(["x.com", "twitter.com"]), .only(["weibo.com", "weibo.cn", "sina.com.cn"]),
            .allExcept(["bilibili.com"]), .only(["bilibili.com"])
        ])
    }

    func testBrowserLoginScopeLeavesOtherSitesAlone() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        func domains() async -> Set<String> {
            Set(await store.httpCookieStore.allCookies().map(\.domain))
        }
        for domain in [".x.com", "m.x.com", "fox.com", ".weibo.cn", ".bilibili.com"] {
            let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: domain, .path: "/", .name: "a", .value: "fake"]))
            await store.httpCookieStore.setCookie(cookie)
        }
        await BrowserLoginScope.only(["x.com", "twitter.com"]).clear(in: store)
        var left = await domains()
        XCTAssertEqual(left, ["fox.com", ".weibo.cn", ".bilibili.com"])
        await BrowserLoginScope.allExcept(["bilibili.com"]).clear(in: store)
        left = await domains()
        XCTAssertEqual(left, [".bilibili.com"])
    }

    func testALoginIsNotSavedForASharedEndingOnlyWebKitKnows() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        for (domain, name) in [(".example.me.uk", "a"), (".other.me.uk", "b"), (".example.de", "c")] {
            let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: domain, .path: "/", .name: name, .value: "fake"]))
            await store.httpCookieStore.setCookie(cookie)
        }
        let names = await store.siteNames()
        let sites: [(String, String?)] = [("www.example.me.uk", "example.me.uk"), ("example.me.uk", "example.me.uk"), ("www.example.de", "example.de"),
                     ("www.no-login.me.uk", nil), ("weibo.com", "weibo.com")]
        for (address, site) in sites {
            let preset = try XCTUnwrap(LoginViewModel.customWebLoginPreset(from: address))
            XCTAssertEqual(LoginViewModel.browserSite(for: preset, in: names), site)
        }
        let cookies = await store.httpCookieStore.allCookies()
        XCTAssertTrue(LoginViewModel.filterAndGroupCookies(cookies, forDomains: [""]).isEmpty)
    }

    func testCustomWebLoginPresetParsing() {
        let presetX = LoginViewModel.customWebLoginPreset(from: "mobile.twitter.com")
        XCTAssertEqual(presetX?.site, "x.com")

        let presetVimeo = LoginViewModel.customWebLoginPreset(from: "vimeo.com/log_in")
        XCTAssertEqual(presetVimeo?.site, "vimeo.com")
        XCTAssertEqual(presetVimeo?.loginURL.absoluteString, "https://vimeo.com/log_in")

        let presetJP = LoginViewModel.customWebLoginPreset(from: "https://video.nicovideo.co.jp/watch")
        XCTAssertEqual(presetJP?.site, "nicovideo.co.jp")

        for (address, site) in [("www.nhk.or.jp", "nhk.or.jp"), ("a.uol.com.br", "uol.com.br"), ("www.tvnz.co.nz", "tvnz.co.nz"),
                                ("www.t.co", "t.co"), ("a.example.com", "example.com")] {
            XCTAssertEqual(LoginViewModel.customWebLoginPreset(from: address)?.site, site)
        }

        XCTAssertNil(LoginViewModel.customWebLoginPreset(from: "com.br"))
        XCTAssertNil(LoginViewModel.customWebLoginPreset(from: "not a url"))
        XCTAssertNil(LoginViewModel.customWebLoginPreset(from: "localhost"))
    }

    // MARK: - Settings Tests

    func testSettingsPreferencesPersistenceClampingAndAvatarCropping() async throws {
        let tempAvatarDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_avatars_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempAvatarDir) }

        let runtime = MockPythonRuntime()
        let updater = MockCoreUpdateService()
        let netGuard = FakeNetGuard(policy: .ask)
        let prefsStore = FakePreferencesStore()
        let vm = SettingsViewModel(
            pythonRuntime: runtime,
            coreUpdateService: updater,
            netGuard: netGuard,
            preferencesStore: prefsStore,
            avatarDirectoryURL: tempAvatarDir
        )

        await vm.load()
        vm.preferences.nickname = "Maple"
        vm.preferences.themeRawValue = AppThemeMode.dark.rawValue
        vm.preferences.oledDark = true
        vm.preferences.saveDestination = .both
        vm.preferences.codecPreference = .quality
        vm.preferences.showHDR = false
        vm.preferences.connectionsPerFile = 99
        vm.preferences.maxConcurrentDownloads = 10
        vm.preferences.defaultDownloadFlags = DownloadFlags(subtitles: true, cover: true, danmaku: true)
        vm.preferences.meteredPolicy = .wifiOnly

        await vm.savePreferences()

        XCTAssertEqual(vm.preferences.connectionsPerFile, 32)
        XCTAssertEqual(vm.preferences.maxConcurrentDownloads, 3)

        let stored = await prefsStore.load()
        XCTAssertEqual(stored.nickname, "Maple")
        XCTAssertEqual(stored.saveDestination, .both)
        XCTAssertEqual(stored.codecPreference, .quality)
        XCTAssertFalse(stored.showHDR)
        XCTAssertTrue(stored.defaultDownloadFlags.danmaku)

        let guardPolicy = await netGuard.policy
        XCTAssertEqual(guardPolicy, .wifiOnly)
        let appliedCount = await runtime.appliedPreferences.count
        XCTAssertEqual(appliedCount, 1)

        // Generate a non-square 200x100 PNG and verify background center-crop to 128x128 square PNG.
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 100))
        let rawPNG = renderer.pngData { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        }
        await vm.saveAvatar(from: rawPNG, targetSize: 128)
        let env = AppEnvironment.emptyPreview
        SettingsView.syncAvatarData(vm.avatarImageData, to: env)
        XCTAssertEqual(vm.preferences.avatarFilename, "avatar.png")
        XCTAssertNotNil(vm.avatarImageData)
        XCTAssertEqual(env.avatarImageData, vm.avatarImageData)
        let croppedImage = vm.avatarImageData.flatMap { UIImage(data: $0) }
        XCTAssertEqual(Int(croppedImage?.size.width ?? 0), 128)
        XCTAssertEqual(Int(croppedImage?.size.height ?? 0), 128)

        await vm.removeAvatar()
        SettingsView.syncAvatarData(vm.avatarImageData, to: env)
        XCTAssertNil(vm.preferences.avatarFilename)
        XCTAssertNil(vm.avatarImageData)
        XCTAssertNil(env.avatarImageData)
    }

    func testSettingsRuntimeSelfCheckCoreUpdateAndAppReleaseCheck() async {
        let runtime = MockPythonRuntime()
        let updater = MockCoreUpdateService()
        let vm = SettingsViewModel(
            pythonRuntime: runtime,
            coreUpdateService: updater,
            netGuard: FakeNetGuard(),
            preferencesStore: FakePreferencesStore()
        )

        await vm.load()
        await vm.runRuntimeSelfCheck()
        XCTAssertEqual(vm.diagnostics?.pythonVersion, "3.13.3")
        XCTAssertEqual(vm.diagnostics?.ytdlpVersion, "2026.12.12")
        XCTAssertEqual(vm.diagnostics?.extractorCount, 1842)
        XCTAssertEqual(vm.diagnostics?.preloadDurationMs, 412)
        XCTAssertTrue(vm.diagnostics?.isReady ?? false)

        await vm.checkLatestCore(channel: .nightly)
        XCTAssertEqual(vm.latestCoreCheck?.latestVersion, "2026.12.15.nightly")
        XCTAssertTrue(vm.latestCoreCheck?.hasUpdate ?? false)

        await vm.installCoreUpdate(channel: .nightly)
        XCTAssertTrue(vm.coreInfo?.isOverrideActive ?? false)
        XCTAssertEqual(vm.coreInfo?.downloadedVersion, "2026.12.15.nightly")
        XCTAssertTrue(vm.statusMessage?.contains("重启 App 后生效") ?? false)

        await vm.resetCoreOverride()
        let didReset = await updater.resetCalled
        XCTAssertTrue(didReset)
        XCTAssertFalse(vm.coreInfo?.isOverrideActive ?? true)

        await vm.checkAppUpdate(currentVersion: "2.8.1", buildVersion: "3")
        XCTAssertEqual(vm.latestAppRelease?.version, "0.2.0")
        XCTAssertTrue(vm.latestAppRelease?.hasNewVersion ?? false)
        XCTAssertEqual(vm.latestAppRelease?.sections.first?.title, "修复")
        let checkedVer = await updater.lastCheckedVersion
        let checkedBuild = await updater.lastCheckedBuild
        XCTAssertEqual(checkedVer, "2.8.1")
        XCTAssertEqual(checkedBuild, "3")
        XCTAssertEqual(vm.statusMessage, "发现新版本 v0.2.0，可通过发布页或 AltStore / SideStore 源更新")

        // Verify up-to-date toast shows the installed build without inventing a release tag
        await updater.setNextRelease(AppReleaseInfo(version: ""))
        await vm.checkAppUpdate(currentVersion: "2.8.1", buildVersion: "4")
        XCTAssertEqual(vm.statusMessage, "当前 App（v2.8.1 (4)）已是最新版本")
        let upToDateBuild = await updater.lastCheckedBuild
        XCTAssertEqual(upToDateBuild, "4")

        // Verify PLAN.md §11 license coverage.
        let names = Set(LicensesView.dependencies.map(\.name))
        XCTAssertTrue(names.contains("CPython 3.13"))
        XCTAssertTrue(names.contains("yt-dlp"))
        XCTAssertTrue(names.contains("mediacommon"))
        XCTAssertTrue(names.contains("GRDB.swift"))
        XCTAssertTrue(names.contains("Nuke & NukeUI"))
    }

    func testTermsDisclaimerSummaryBundleAndMarkdownParsing() throws {
        XCTAssertEqual(TermsDisclaimerContent.fullLinkTitle, "完整的使用条款与免责声明")
        XCTAssertTrue((4...6).contains(TermsDisclaimerContent.summaryLines.count))
        let joinedSummary = TermsDisclaimerContent.summaryLines.joined(separator: "\n")
        XCTAssertTrue(joinedSummary.contains("合法个人用途"))
        XCTAssertTrue(joinedSummary.contains("DRM"))
        XCTAssertTrue(joinedSummary.contains("自行承担"))
        XCTAssertTrue(joinedSummary.contains("现状"))
        XCTAssertTrue(joinedSummary.contains("未签名"))
        XCTAssertEqual(
            TermsDisclaimerContent.githubURL.absoluteString,
            "https://github.com/KlaraGraff/link-downloader/blob/apple/%E4%BD%BF%E7%94%A8%E6%96%87%E6%A1%A3/Apple%E7%89%88%E4%BD%BF%E7%94%A8%E6%9D%A1%E6%AC%BE%E4%B8%8E%E5%85%8D%E8%B4%A3%E5%A3%B0%E6%98%8E.md"
        )

        let bundled = try XCTUnwrap(TermsDisclaimerContent.loadBundledMarkdown())
        XCTAssertTrue(bundled.contains("# Apple 版（macOS / iOS）使用条款与免责声明"))
        XCTAssertTrue(bundled.contains("## 四、iOS 版的特别说明"))
        XCTAssertTrue(bundled.contains("# Terms of use and disclaimer for the Apple builds (macOS / iOS)"))

        let blocks = TermsDisclaimerContent.parseBlocks(bundled)
        XCTAssertTrue(blocks.contains { if case .title(_, let t) = $0 { return t.contains("使用条款与免责声明") }; return false })
        XCTAssertTrue(blocks.contains { if case .heading(_, let t) = $0 { return t.contains("严禁的用途") }; return false })
        XCTAssertTrue(blocks.contains { if case .divider = $0 { return true }; return false })

        let resolved = TermsDisclaimerContent.resolveRelativeLinks("[GPL-3.0](../LICENSE)")
        XCTAssertTrue(resolved.contains("https://github.com/KlaraGraff/link-downloader/blob/apple/LICENSE"))
    }

    func testTermsDisclaimerViewsRenderInSimulator() async throws {
        let size = CGSize(width: 393, height: 852)

        func renderView<V: View>(_ view: V) async -> Data {
            let host = UIHostingController(rootView: view.environment(\.palette, .light))
            let window: UIWindow
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                window = UIWindow(windowScene: scene)
                window.frame = scene.coordinateSpace.bounds
            } else {
                window = UIWindow(frame: CGRect(origin: .zero, size: size))
            }
            window.overrideUserInterfaceStyle = .light
            window.backgroundColor = UIColor(red: 0.976, green: 0.976, blue: 0.969, alpha: 1.0)
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try? await Task.sleep(nanoseconds: 700_000_000)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let renderer = UIGraphicsImageRenderer(size: window.bounds.size)
            let data = renderer.pngData { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            window.isHidden = true
            window.rootViewController = nil
            return data
        }

        let aboutPNG = await renderView(NavigationStack { LicensesView() })
        let fullTermsPNG = await renderView(NavigationStack { TermsDisclaimerView() })
        XCTAssertGreaterThan(aboutPNG.count, 5_000)
        XCTAssertGreaterThan(fullTermsPNG.count, 5_000)

        if let outDir = ProcessInfo.processInfo.environment["LD_TERMS_SCREENSHOT_DIR"], !outDir.isEmpty {
            let dirURL = URL(fileURLWithPath: outDir, isDirectory: true)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try aboutPNG.write(to: dirURL.appendingPathComponent("ios-about-licenses.png"))
            try fullTermsPNG.write(to: dirURL.appendingPathComponent("ios-terms-full.png"))
        }
    }

    func testProxyCredentialsRejectedAndMigrationNoticeShown() async throws {
        let raw = "http://test:FAKE_ONLY@proxy.invalid:8888"
        for address in [raw, "test@proxy.invalid:8888", "socks://:pass@proxy.invalid:1080",
                        "https://@proxy.invalid:8080", "socks5h://%FF@proxy.invalid:1080"] {
            let error = try XCTUnwrap(ProxySyncService.validateManualProxy(address))
            XCTAssertFalse(error.contains("FAKE_ONLY"))
        }

        let memory = InMemoryPreferencesBacking()
        memory.set(try JSONEncoder().encode(AppPreferences(proxyURL: raw)),
                   forKey: UserDefaultsPreferencesStore.defaultKey)
        let store = UserDefaultsPreferencesStore(backing: memory)
        _ = await store.load() // Launch sync may run before Settings opens.
        let vm = SettingsViewModel(preferencesStore: store)
        await vm.load()
        XCTAssertEqual(vm.preferences.proxyURL, "")
        XCTAssertNotNil(vm.proxyErrorMessage)
        let saved = await vm.saveProxy(raw)
        XCTAssertFalse(saved)
        XCTAssertEqual(vm.preferences.proxyURL, "")
        XCTAssertFalse(try XCTUnwrap(vm.proxyErrorMessage).contains("FAKE_ONLY"))
    }

    func testProxySyncServiceParsingValidationAndDualEnginePush() async throws {
        // Normalization & validation
        XCTAssertEqual(ProxySyncService.normalizeManualProxy("  127.0.0.1:7890 "), "http://127.0.0.1:7890")
        XCTAssertEqual(ProxySyncService.normalizeManualProxy("socks://127.0.0.1:1080"), "socks5://127.0.0.1:1080")
        XCTAssertEqual(ProxySyncService.normalizeManualProxy("   "), "")
        XCTAssertNil(ProxySyncService.validateManualProxy(""))
        XCTAssertNil(ProxySyncService.validateManualProxy("http://127.0.0.1:7890"))
        XCTAssertNil(ProxySyncService.validateManualProxy("socks5://127.0.0.1:1080"))
        XCTAssertNil(ProxySyncService.validateManualProxy("127.0.0.1:7890"))
        XCTAssertNotNil(ProxySyncService.validateManualProxy("ftp://127.0.0.1:21"))
        XCTAssertNotNil(ProxySyncService.validateManualProxy("http://127.0.0.1"))
        XCTAssertNotNil(ProxySyncService.validateManualProxy("http://127.0.0.1:7890 extra"))

        // System proxy dictionary parsing (HTTPS > HTTP > SOCKS5, plus IPv6 bracketing)
        XCTAssertEqual(
            ProxySyncService.parseSystemProxy(from: [
                "HTTPSEnable": 1,
                "HTTPSProxy": "127.0.0.1",
                "HTTPSPort": 7890
            ]),
            "http://127.0.0.1:7890"
        )
        XCTAssertEqual(
            ProxySyncService.parseSystemProxy(from: [
                "HTTPEnable": true,
                "HTTPProxy": "192.168.1.2",
                "HTTPPort": 8080
            ]),
            "http://192.168.1.2:8080"
        )
        XCTAssertEqual(
            ProxySyncService.parseSystemProxy(from: [
                "SOCKSEnable": 1,
                "SOCKSProxy": "::1",
                "SOCKSPort": 1080
            ]),
            "socks5://[::1]:1080"
        )
        XCTAssertEqual(
            ProxySyncService.parseSystemProxy(from: [
                "HTTPEnable": 0,
                "HTTPProxy": "127.0.0.1",
                "HTTPPort": 7890
            ]),
            ""
        )

        // End-to-end sync pushes to both pythonRuntime.setProxy and panEngine.tgConfig(proxy:)
        let runtime = MockPythonRuntime()
        let panEngine = FakePanEngine()
        let prefsStore = FakePreferencesStore()
        let vm = SettingsViewModel(
            pythonRuntime: runtime,
            coreUpdateService: MockCoreUpdateService(),
            netGuard: FakeNetGuard(),
            preferencesStore: prefsStore,
            panEngine: panEngine
        )

        // Invalid input rejected without modifying stored value
        let badSaved = await vm.saveProxy("ftp://127.0.0.1:21") { "http://10.0.0.1:8888" }
        XCTAssertFalse(badSaved)
        XCTAssertNotNil(vm.proxyErrorMessage)

        // Valid manual SOCKS5 overrides system proxy
        let manualSaved = await vm.saveProxy("socks5://127.0.0.1:1080") { "http://10.0.0.1:8888" }
        XCTAssertTrue(manualSaved)
        XCTAssertNil(vm.proxyErrorMessage)
        XCTAssertEqual(vm.preferences.proxyURL, "socks5://127.0.0.1:1080")
        let storedAfterManual = await prefsStore.load()
        XCTAssertEqual(storedAfterManual.proxyURL, "socks5://127.0.0.1:1080")
        let pyProxies1 = await runtime.appliedProxies
        XCTAssertEqual(pyProxies1.last, "socks5://127.0.0.1:1080")
        let panSettings1 = try await panEngine.getSettings()
        XCTAssertEqual(panSettings1.proxyURL, "socks5://127.0.0.1:1080")

        // Clearing manual proxy falls back to system proxy and pushes it to both engines
        let clearedSaved = await vm.saveProxy("") { "http://10.0.0.1:8888" }
        XCTAssertTrue(clearedSaved)
        XCTAssertEqual(vm.preferences.proxyURL, "")
        let pyProxies2 = await runtime.appliedProxies
        XCTAssertEqual(pyProxies2.last, "http://10.0.0.1:8888")
        let panSettings2 = try await panEngine.getSettings()
        XCTAssertEqual(panSettings2.proxyURL, "http://10.0.0.1:8888")
    }

    // MARK: - QR Scanner Tests

    func testQRVisionDecodesSyntheticQRImageAndExtractsLink() async throws {
        let targetURL = "https://www.bilibili.com/video/BV1GJ411x7h7"
        let qrPNG = try XCTUnwrap(makeSyntheticQRPNG(text: "分享给你 \(targetURL)"))

        let decoded = try QRScannerViewModel.detectQRCodes(in: qrPNG)
        XCTAssertEqual(decoded.first, "分享给你 \(targetURL)")

        let vm = QRScannerViewModel(parseService: FakeParseService())
        let extracted = await vm.scanPhotoData(qrPNG)
        XCTAssertEqual(extracted, targetURL)
        XCTAssertEqual(vm.extractedLinks, [targetURL])
        XCTAssertNil(vm.errorMessage)
        XCTAssertNil(vm.detectedNonLinkText)
    }

    func testQRNonLinkPayloadAndBlankImageGracefulHandling() async throws {
        let nonLinkQR = try XCTUnwrap(makeSyntheticQRPNG(text: "微信号：demo_user_123"))
        let vm = QRScannerViewModel(parseService: FakeParseService())

        let result = await vm.scanPhotoData(nonLinkQR)
        XCTAssertNil(result)
        XCTAssertEqual(vm.detectedNonLinkText, "微信号：demo_user_123")

        let blankRenderer = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120))
        let blankPNG = blankRenderer.pngData { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
        }
        let blankResult = await vm.scanPhotoData(blankPNG)
        XCTAssertNil(blankResult)
        XCTAssertNotNil(vm.errorMessage)

        XCTAssertTrue(QRScannerViewModel.isRecognizedLinkText("magnet:?xt=urn:btih:0123456789abcdef"))
        XCTAssertTrue(QRScannerViewModel.isRecognizedLinkText("BV1GJ411x7h7"))
        XCTAssertFalse(QRScannerViewModel.isRecognizedLinkText("只是普通文字"))

        vm.refreshCameraAvailability()
        #if targetEnvironment(simulator)
        XCTAssertFalse(vm.isCameraAvailable)
        XCTAssertEqual(vm.cameraStatus, .unsupportedHardware)
        #endif
    }

    // MARK: - Help Tests

    func testHelpLoadsGuideSupportsMultiKeywordSearchAndTourNavigation() async {
        let sampleGuide = HelpGuideContent(
            tour: [
                HelpGuideEntry(title: "复制链接即可下载", body: "点击首页**粘贴**按钮即可解析。"),
                HelpGuideEntry(title: "文件保存位置", body: "默认保存到相册或「文件」App。")
            ],
            usage: [
                HelpGuideEntry(title: "网站登录和 Cookie", body: "在登录页可导入 **cookies.txt** 或网页登录。")
            ],
            faq: [
                HelpGuideEntry(title: "YouTube 提示人机验证", body: "导入登录信息并开启代理后重试。"),
                HelpGuideEntry(title: "B站大会员 4K 画质", body: "在设置中扫码登录 B站账号。")
            ]
        )
        let vm = HelpViewModel(helpService: MockHelpService(result: .success(sampleGuide)))

        await vm.load()
        XCTAssertEqual(vm.guide.tour.count, 2)
        XCTAssertEqual(vm.guide.usage.count, 1)
        XCTAssertEqual(vm.guide.faq.count, 2)
        XCTAssertNil(vm.errorMessage)

        // Multi-keyword search ignoring ** markdown markers.
        vm.searchQuery = "cookies 网页"
        XCTAssertTrue(vm.isSearching)
        XCTAssertEqual(vm.filteredUsage.count, 1)
        XCTAssertTrue(vm.filteredFAQ.isEmpty)
        XCTAssertTrue(vm.isExpanded(sampleGuide.usage[0]))

        // Full-width space search on FAQ.
        vm.searchQuery = "B站　4K"
        XCTAssertEqual(vm.filteredFAQ.map(\.title), ["B站大会员 4K 画质"])

        // Clear search & verify manual expansion toggling.
        vm.searchQuery = ""
        XCTAssertFalse(vm.isExpanded(sampleGuide.faq[0]))
        vm.setExpanded(true, for: sampleGuide.faq[0])
        XCTAssertTrue(vm.isExpanded(sampleGuide.faq[0]))

        // Tour step clamping.
        vm.openTour(at: 99)
        XCTAssertTrue(vm.isTourSheetPresented)
        XCTAssertEqual(vm.activeTourStepIndex, 1)
    }

    func testAppReleaseNotesViewAndUpdateSectionRenderOnSimulator() async {
        let renderedInline = AppReleaseNotesView.inlineMarkdown("合并发布（`v2.8.1-apple.4`）与 **iOS 专属** 优化")
        XCTAssertTrue(String(renderedInline.characters).contains("v2.8.1-apple.4"))
        XCTAssertTrue(String(renderedInline.characters).contains("iOS 专属"))

        let vm = SettingsViewModel(
            pythonRuntime: MockPythonRuntime(),
            coreUpdateService: MockCoreUpdateService(),
            netGuard: FakeNetGuard(),
            preferencesStore: FakePreferencesStore(),
            distribution: .sideload
        )
        vm.latestAppRelease = AppReleaseInfo(
            version: "2.8.1-apple.4",
            pageURL: URL(string: "https://github.com/KlaraGraff/link-downloader/releases/tag/v2.8.1-apple.4"),
            notes: "raw fallback notes should not be shown when sections exist",
            sections: [
                AppReleaseNoteSection(
                    title: "新功能",
                    items: [
                        "macOS 与 iOS 合并为同一 GitHub Release（`v2.8.1-apple.4`）",
                        "检查更新仅展示 **iOS 端** 变更与本地化发布日期"
                    ]
                ),
                AppReleaseNoteSection(
                    title: "修复",
                    items: [
                        "统一显示完整版本号 `v2.8.1-apple.<build>` 并按 Info.plist build 比对"
                    ]
                )
            ],
            publishedAt: "2026-12-16T08:15:00Z"
        )

        let rootView = NavigationStack {
            RuntimeSelfCheckView(
                viewModel: vm,
                appShortVersion: "2.8.1",
                appBuildVersion: "3"
            )
        }
        .environment(AppEnvironment.preview)
        .environment(\.locale, Locale(identifier: "zh_Hans_CN"))

        let hosting = UIHostingController(rootView: rootView)
        let windowSize = CGSize(width: 393, height: 852)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: windowSize))
        }
        window.frame = CGRect(origin: .zero, size: windowSize)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(350))

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView, sv.contentSize.height > sv.bounds.height {
                return sv
            }
            for sub in view.subviews {
                if let found = findScrollView(in: sub) {
                    return found
                }
            }
            return nil
        }

        if let scrollView = findScrollView(in: hosting.view) {
            let maxY = max(
                -scrollView.adjustedContentInset.top,
                scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
            )
            scrollView.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
            scrollView.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(250))
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2.0
        let renderer = UIGraphicsImageRenderer(size: window.bounds.size, format: format)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        XCTAssertGreaterThan(image.size.width, 0)
        XCTAssertGreaterThan(image.size.height, 0)

        let attachment = XCTAttachment(image: image)
        attachment.name = "ios-update-section.png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - Helper

    private func makeSyntheticQRPNG(text: String) -> Data? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }

        // Add quiet-zone white margin so Vision barcode detector reliably recognizes it.
        let margin: CGFloat = 24
        let size = CGSize(width: CGFloat(cgImage.width) + margin * 2, height: CGFloat(cgImage.height) + margin * 2)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.pngData { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            UIImage(cgImage: cgImage).draw(in: CGRect(x: margin, y: margin, width: CGFloat(cgImage.width), height: CGFloat(cgImage.height)))
        }
    }
}
