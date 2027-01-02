import CoreKit
import SwiftUI
import WebKit

/// The page of a site that asks whether a person is there. The user answers it; the app only hands the visitor
/// cookies on (`Verify.kt`, `SiteLoginActivity.kt`).
struct HumanCheck: Identifiable, Equatable, Sendable {
    /// Main domain, as in SITES of app/human_check.py.
    let site: String
    let url: String
    /// The page that asked; empty = the latest one Python remembers.
    let page: String

    var id: String { site + url + page }

    private static let known: [String: (name: String, domains: [String])] = [
        "douyin.com": ("抖音", ["douyin.com", "iesdouyin.com", "snssdk.com"]),
        "kuaishou.com": ("快手", ["kuaishou.com", "gifshow.com", "chenzhongtech.com", "kuaishouapp.com"])
    ]

    /// Its answer stays in memory. Other sites keep theirs like a login.
    var isKnown: Bool { Self.known[site] != nil }
    var name: String { Self.known[site]?.name ?? site }

    /// Sites without a check in the app: their login does not work in a page inside it.
    static func isOffered(site: String) -> Bool { !["bilibili.com", "youtube.com"].contains(site) }

    /// The site and the domains whose cookies belong to it. Nil when the browser has nothing of that site.
    /// `com.br` and the like are shared by many sites, so the browser says which site the page belongs to.
    func scope(page: URL, browserSites: [String]) -> (site: String, domains: [String])? {
        if let known = Self.known[site] { return (site, known.domains) }
        let preset = WebLoginSitePreset(site: site, displayName: name, loginURL: page)
        return LoginViewModel.browserSite(for: preset, in: browserSites).map { ($0, LoginViewModel.domains(for: $0)) }
    }

    /// Cookies that show a login. Empty = it cannot be told.
    private var loginNames: [String] {
        switch site {
        case "douyin.com": ["sessionid"]
        case "fanqienovel.com": ["sessionid", "sessionid_ss"]
        case "pixiv.net": ["PHPSESSID"]
        default: LoginViewModel.keyCookieNames(for: site)
        }
    }

    func loginValues(_ cookies: [String: [String: String]]) -> Set<String> {
        Set(cookies.values.flatMap { row in loginNames.compactMap { row[$0] } }.filter { !$0.isEmpty })
    }

    /// Nil = nothing to save. Visitor cookies never replace a saved login.
    func loginToSave(_ cookies: [String: [String: String]], before: Set<String>) -> [String: [String: String]]? {
        if loginNames.isEmpty { return isKnown || cookies.isEmpty ? nil : cookies }
        guard !loginValues(cookies).subtracting(before).isEmpty else { return nil }
        return isKnown ? cookies.filter { $0.key == site } : cookies
    }

    static func errorText(site: String) -> String { known[site].map { "\($0.name)要求人机验证" } ?? "" }

    static func usesDesktopPage(_ url: URL) -> Bool { ["www.douyin.com", "www.kuaishou.com"].contains(url.host?.lowercased()) }
}

/// Looked at once a second: the check was seen, and then gone twice in a row (once can be a page reloading).
struct HumanCheckWatch {
    private(set) var isShown = false
    private var wasShown = false
    private var clear = 0

    mutating func look(_ shown: Bool) -> Bool {
        isShown = shown
        wasShown = wasShown || shown
        clear = shown ? 0 : clear + 1
        return wasShown && clear > 1
    }
}

struct HumanCheckSheet: View {
    let check: HumanCheck
    let flow: any ParseFlowService
    let auth: any AuthService
    let onPassed: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @State private var browser = HumanCheckBrowser()
    @State private var watch = HumanCheckWatch()
    @State private var status = ""
    @State private var script = ""
    @State private var page: URL?
    @State private var loginBefore: Set<String> = []
    @State private var hasAsked = false
    @State private var isSaving = false

    private static let notOpen = "网页还没有打开：检查网络，重新加载，做完验证再点「完成」"

    private var tip: String {
        let zoom = page.map(HumanCheck.usesDesktopPage) == true ? "。字太小可以用两个手指放大" : ""
        return (check.isKnown
            ? "\(check.name)要看看是不是真人，软件不能代替：在下面自己点一下、拖一下，做完会接着往下走。"
            : "网站要看看是不是真人，软件不能代替：在下面自己点一下、拖一下，看得到视频了会接着找。")
            + "没有弹出验证、网页能正常看的，点右上角的「完成」" + zoom
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(palette.subtle)
                if let page {
                    HumanCheckWebView(url: page, browser: browser)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("人机验证 · \(check.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { Task { await done() } }
                        .disabled(isSaving || page == nil)
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { browser.webView?.goBack() } label: { Image(systemName: "chevron.backward") }
                        .disabled(!browser.canGoBack)
                        .accessibilityLabel("后退")
                    Spacer()
                    Button { browser.reload(page) } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("刷新页面")
                }
            }
        }
        .interactiveDismissDisabled() // a drag belongs to the check in the page
        .task { await follow() }
    }

    private func follow() async {
        let found = await flow.humanCheckPage(site: check.site, url: check.url, page: check.page)
        script = found.script
        let first = AppLaunchMode.current == .uiTest
            ? URL(string: "data:text/html;charset=utf-8,%3Ch1%3EOffline%20check%3C/h1%3E") : URL(string: found.page)
        if let first { loginBefore = check.loginValues(await cookies(page: first).found) }
        page = first
        status = page == nil ? Self.notOpen : tip
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !isSaving, browser.isOpen, let shown = await browser.ask(script) else { continue }
            if status == Self.notOpen { status = tip }
            if watch.look(shown) { await pass() }
        }
    }

    private func done() async {
        // Some sites do not change their page after the check: a second tap is believed.
        if watch.isShown && !hasAsked {
            hasAsked = true
            status = "看着还停在验证上：做完以后会自动接着走。已经做完了的话，再点一次「完成」"
        } else {
            await pass()
        }
    }

    private func pass() async {
        guard !isSaving else { return }
        guard browser.isOpen, let page else {
            status = Self.notOpen
            return
        }
        isSaving = true
        defer { isSaving = false }
        status = "好了，正在接着往下做…"
        let (site, found) = await cookies(page: page)
        do {
            if check.isKnown { try await flow.humanCheckPassed(site: check.site, page: page.absoluteString, cookies: found) }
            if let login = check.loginToSave(found, before: loginBefore) {
                _ = try await auth.saveSiteCookies(site: site, cookiesByDomain: login)
            }
            onPassed()
            dismiss()
        } catch {
            watch = HumanCheckWatch()
            status = (error as? ParseErrorInfo)?.title ?? "没有存下来，请检查手机的可用空间，再点一次「完成」"
        }
    }

    private func cookies(page: URL) async -> (site: String, found: [String: [String: String]]) {
        let store = HumanCheckBrowser.store
        guard let scope = check.scope(page: page, browserSites: await store.siteNames()) else { return (check.site, [:]) }
        return (scope.site, LoginViewModel.filterAndGroupCookies(await store.httpCookieStore.allCookies(), forDomains: scope.domains))
    }
}

@Observable
@MainActor
final class HumanCheckBrowser {
    static let store: WKWebsiteDataStore = AppLaunchMode.current == .live ? .default() : .nonPersistent()

    @ObservationIgnored weak var webView: WKWebView?
    var canGoBack = false
    /// A page is shown, and the last load did not fail.
    var isOpen = false

    func reload(_ first: URL?) {
        if webView?.url != nil { webView?.reload() } else if let first { webView?.load(URLRequest(url: first)) }
    }

    /// Nil when the page does not answer.
    func ask(_ script: String) async -> Bool? {
        guard let webView, !script.isEmpty else { return nil }
        return await withCheckedContinuation { answer in
            webView.evaluateJavaScript(script) { value, error in
                answer.resume(returning: error == nil ? (value as? String) == "yes" : nil)
            }
        }
    }
}

private struct HumanCheckWebView: UIViewRepresentable {
    let url: URL
    let browser: HumanCheckBrowser

    func makeCoordinator() -> Coordinator { Coordinator(browser: browser) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = HumanCheckBrowser.store
        config.allowsInlineMediaPlayback = true
        // The check must be passed on the same kind of page that asked for it.
        config.defaultWebpagePreferences.preferredContentMode = HumanCheck.usesDesktopPage(url) ? .desktop : .mobile
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        browser.webView = webView
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let browser: HumanCheckBrowser

        init(browser: HumanCheckBrowser) { self.browser = browser }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            browser.isOpen = true
            browser.canGoBack = webView.canGoBack
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            browser.canGoBack = webView.canGoBack
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            let code = (error as NSError).code
            // A refused "open the app" link or a newer load: the page is still there.
            if code != NSURLErrorCancelled && code != 102 { browser.isOpen = false }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            browser.isOpen = false
            webView.reload()
        }

        /// Links that would open the site's own app are ignored.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            let scheme = action.request.url?.scheme?.lowercased() ?? "about"
            return ["http", "https", "about", "data", "blob"].contains(scheme) ? .allow : .cancel
        }

        func webView(
            _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
            for action: WKNavigationAction, windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if action.targetFrame == nil, action.request.url != nil { webView.load(action.request) }
            return nil
        }
    }
}
