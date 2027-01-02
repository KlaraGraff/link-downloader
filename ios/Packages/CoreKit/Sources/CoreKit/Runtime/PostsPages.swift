import Foundation
#if canImport(WebKit)
import WebKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// The rules for the web pages that Douyin and Kuaishou lists are read from
/// (`openPosts`, `readPosts` and `closePosts` in Android's `PageFetcher.kt`).
enum PostsPageRules {
    static let douyin = "https://www.douyin.com"
    static let kuaishou = "https://www.kuaishou.com"

    /// The only pages that may be opened, and the origin that the observer script may run on.
    static func origin(of url: String) -> String? {
        if url.hasPrefix(douyin + "/") { return douyin }
        let list = #"^https://www\.kuaishou\.com/(?:profile|short-video)/[a-zA-Z0-9_-]+/?(?:[?#].*)?$"#
        return url.range(of: list, options: .regularExpression) == nil ? nil : kuaishou
    }

    /// May the page itself move on to `url`?
    static func allowsMainFrame(_ url: URL?, origin: String) -> Bool {
        guard let url else { return false }
        if origin == kuaishou { return Self.origin(of: url.absoluteString) == origin }
        return url.scheme == "https" && ["www.douyin.com", "www.iesdouyin.com", "m.douyin.com"].contains(url.host)
    }

    /// The user's own favourites: only the account that opened them may read on.
    static func isPrivate(_ url: String) -> Bool {
        var page = url.prefix { $0 != "?" }
        while page.last == "/" { page.removeLast() }
        return page == "https://www.douyin.com/user/self"
    }

    /// The one Douyin account in these cookies. Several different ones count as none.
    static func douyinSession(_ cookies: [HTTPCookie]) -> String? {
        let values = Set(cookies.filter { $0.name == "sessionid" }.map(\.value))
        guard values.count == 1, let value = values.first,
              !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return value
    }

    static func applies(_ cookie: HTTPCookie, to url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if let expires = cookie.expiresDate, expires <= Date() { return false }
        let domain = cookie.domain.lowercased()
        let path = url.path.isEmpty ? "/" : url.path
        let base = cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/"
        guard cookie.path.isEmpty || path == cookie.path || path.hasPrefix(base) else { return false }
        return domain.hasPrefix(".") ? host == domain.dropFirst() || host.hasSuffix(domain) : host == domain
    }

    /// One line as a site writes it in `Set-Cookie`. A cookie for another site is refused.
    static func cookie(line: String, for url: URL) -> HTTPCookie? {
        let parts = line.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let host = url.host?.lowercased(), let pair = parts.first, let equals = pair.firstIndex(of: "="),
              equals != pair.startIndex else { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: String(pair[..<equals]), .value: String(pair[pair.index(after: equals)...]), .domain: host, .path: "/",
        ]
        for part in parts.dropFirst() {
            let field = part.split(separator: "=", maxSplits: 1).map(String.init)
            let value = field.count > 1 ? field[1] : ""
            switch field.first?.lowercased() {
            case "path": properties[.path] = value.isEmpty ? "/" : value
            case "domain":
                let domain = value.lowercased().drop { $0 == "." }
                guard domain.contains("."), host == domain || host.hasSuffix("." + domain) else { return nil }
                properties[.domain] = "." + domain
            case "max-age":
                if let seconds = TimeInterval(value) { properties[.expires] = Date(timeIntervalSinceNow: seconds) }
            case "secure": properties[.secure] = "TRUE"
            case "httponly": properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
            default: break
            }
        }
        return HTTPCookie(properties: properties)
    }

    /// The saved login, unless the page already has it: then the page's own cookies are newer.
    static func cookiesToLend(_ login: String, for url: URL, stored: [HTTPCookie]) -> [HTTPCookie] {
        let cookies = login.split(separator: "\n").map { cookie(line: String($0), for: url) }
        guard let first = cookies.first, let key = first else { return [] }
        if stored.contains(where: { $0.name == key.name && $0.value == key.value && applies($0, to: url) }) { return [] }
        return cookies.compactMap { $0 }
    }

    static func observer(_ script: String, origin: String) -> String {
        "if (location.origin === '\(origin)') {\n\(script)\n}"
    }
}

/// Web pages that stay open while a list is read. Python opens and closes them by key.
@MainActor
final class PostsPages {
    #if canImport(WebKit)
    @MainActor
    private final class Page: NSObject, WKNavigationDelegate {
        let view: WKWebView
        let url: URL
        let origin: String
        var account: String?

        init(view: WKWebView, url: URL, origin: String) {
            self.view = view
            self.url = url
            self.origin = origin
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            if let frame = action.targetFrame, !frame.isMainFrame {
                decisionHandler(["https", "http", "about"].contains(action.request.url?.scheme ?? "") ? .allow : .cancel)
            } else {
                let known = PostsPageRules.allowsMainFrame(action.request.url, origin: origin)
                decisionHandler(action.targetFrame != nil && known ? .allow : .cancel)
            }
        }
    }

    /// Posts are listed from the page's own data. Their videos are not downloaded.
    /// One rule for each pattern: WebKit refuses a whole list when a pattern in it contains `|`.
    private static let blockedMedia = """
    [{"trigger": {"url-filter": ".*", "resource-type": ["media"]}, "action": {"type": "block"}},
     {"trigger": {"url-filter": "\\\\.mp4"}, "action": {"type": "block"}},
     {"trigger": {"url-filter": "\\\\.m4s"}, "action": {"type": "block"}},
     {"trigger": {"url-filter": "\\\\.flv"}, "action": {"type": "block"}},
     {"trigger": {"url-filter": "douyinvod\\\\.com"}, "action": {"type": "block"}}]
    """

    static func mediaRules() async throws -> WKContentRuleList? {
        try await WKContentRuleListStore.default()?.compileContentRuleList(
            forIdentifier: "posts-no-media", encodedContentRuleList: blockedMedia)
    }

    private let makeDataStore: @MainActor @Sendable () -> WKWebsiteDataStore
    private let load: @MainActor @Sendable (WKWebView, URL) -> Void
    private var pages: [String: Page] = [:]
    /// Keys whose page is still being prepared. Closing one of them stops that.
    private var opening: Set<String> = []

    nonisolated init(
        makeDataStore: @escaping @MainActor @Sendable () -> WKWebsiteDataStore,
        load: @escaping @MainActor @Sendable (WKWebView, URL) -> Void = { $0.load(URLRequest(url: $1)) }
    ) {
        self.makeDataStore = makeDataStore
        self.load = load
    }

    func open(key: String, url address: String, observer: String, login: String) async -> Bool {
        guard !key.isEmpty, let origin = PostsPageRules.origin(of: address), let url = URL(string: address) else { return false }
        close(key: key)
        opening.insert(key)
        defer { opening.remove(key) }

        let rules = try? await Self.mediaRules()
        guard opening.contains(key) else { return false }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = makeDataStore()
        config.mediaTypesRequiringUserActionForPlayback = .all
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        if let rules { config.userContentController.add(rules) }
        config.userContentController.addUserScript(WKUserScript(
            source: PostsPageRules.observer(observer, origin: origin), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // As wide as a window on a computer, so that the site lays out its list.
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        view.customUserAgent = PageFetcher.desktopUserAgent
        let page = Page(view: view, url: url, origin: origin)

        let jar = config.websiteDataStore.httpCookieStore
        for cookie in PostsPageRules.cookiesToLend(login, for: url, stored: await jar.allCookies()) {
            await jar.setCookie(cookie)
        }
        if PostsPageRules.isPrivate(address) {
            let lent = login.split(separator: "\n").compactMap { PostsPageRules.cookie(line: String($0), for: url) }
            guard let account = PostsPageRules.douyinSession(lent), await currentAccount(page) == account else { return false }
            page.account = account
        }
        guard opening.contains(key) else { return false }

        view.navigationDelegate = page
        pages[key] = page
        Self.attach(view)
        load(view, url)
        return true
    }

    /// Runs `script` in the page. Empty: no page, or no answer yet.
    func read(key: String, script: String) async -> String {
        guard let page = pages[key] else { return "" }
        if let account = page.account, await currentAccount(page) != account { return #"{"block":"login"}"# }
        guard pages[key] === page else { return "" }
        Self.attach(page.view)
        return (try? await page.view.evaluateJavaScript(script)) as? String ?? ""
    }

    /// Is the account that these favourites were read with still the one in the web view?
    func verifyLogin(key: String) async -> Bool {
        guard let page = pages[key], let account = page.account, await currentAccount(page) == account else { return false }
        return pages[key] === page
    }

    func close(key: String) {
        opening.remove(key)
        guard let page = pages.removeValue(forKey: key) else { return }
        page.view.navigationDelegate = nil
        page.view.stopLoading()
        #if os(iOS)
        page.view.removeFromSuperview()
        #endif
    }

    private func currentAccount(_ page: Page) async -> String? {
        let cookies = await page.view.configuration.websiteDataStore.httpCookieStore.allCookies()
        return PostsPageRules.douyinSession(cookies.filter { PostsPageRules.applies($0, to: page.url) })
    }

    /// WebKit slows down pages that are in no window, and their lists stop loading. So the page sits behind the app.
    private static func attach(_ view: WKWebView) {
        #if os(iOS)
        guard view.window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) else { return }
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        window.insertSubview(view, at: 0)
        #endif
    }
    #else
    nonisolated init() {}
    func open(key: String, url: String, observer: String, login: String) async -> Bool { false }
    func read(key: String, script: String) async -> String { "" }
    func verifyLogin(key: String) async -> Bool { false }
    func close(key: String) {}
    #endif
}
