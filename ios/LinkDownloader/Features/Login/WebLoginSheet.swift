import CoreKit
import SwiftUI
import WebKit

/// Native `WKWebView` sheet for logging into Bilibili or other websites and extracting cookies via `WKHTTPCookieStore`.
struct WebLoginSheet: View {
    let preset: WebLoginSitePreset
    let clearExistingCookies: Bool
    let viewModel: LoginViewModel
    /// The page where the user proves to be human. Then a login is saved if there is one, and not asked for otherwise.
    var verificationURL: URL?
    /// Takes the cookies of a passed human check. Then nothing is saved as a login.
    var onVerified: (([String: [String: String]]) async throws -> Void)?
    /// Called after the page closed with a result, not when it was cancelled.
    var onFinish: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var webController = WebLoginController()
    @State private var bannerText: String = ""
    @State private var isSaving: Bool = false
    @State private var didSaveSuccessfully: Bool = false
    /// The login the site refused last: it is not sent again by itself, only with 「完成」.
    @State private var refusedLogin: Set<String> = []
    @State private var isCancelled = false

    private var startURL: URL {
        guard AppLaunchMode.current == .uiTest else { return verificationURL ?? preset.loginURL }
        return URL(string: "data:text/html;charset=utf-8,%3Ch1%3EOffline%20login%20fixture%3C/h1%3E")!
    }

    private var isBilibili: Bool {
        preset.site.lowercased() == "bilibili.com"
    }

    private var keyCookieNames: [String] {
        LoginViewModel.keyCookieNames(for: preset.site)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                guidanceBanner
                if webController.isLoading {
                    ProgressView(value: webController.estimatedProgress)
                        .progressViewStyle(.linear)
                        .tint(palette.accent)
                }

                WebLoginWebView(
                    initialURL: startURL,
                    presetToClear: clearExistingCookies ? preset : nil,
                    usesDesktopPage: LoginViewModel.usesDesktopPage(preset.site, verifying: verificationURL),
                    controller: webController
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle(verificationURL == nil ? "登录 \(preset.displayName)" : "安全验证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        isCancelled = true
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await saveCookies(manual: true) }
                    } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text("完成")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isSaving)
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button {
                        webController.goBack()
                    } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .disabled(!webController.canGoBack)
                    .accessibilityLabel("后退")

                    Button {
                        webController.reload(orOpen: startURL)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新页面")

                    Spacer()

                    if !webController.currentHost.isEmpty {
                        Text(webController.currentHost)
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Button {
                        Task {
                            await webController.clearLogin(for: preset)
                            webController.load(url: startURL)
                            bannerText = "已清除网页旧登录缓存，请重新登录"
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("清除网页 Cookie 并重新加载")
                }
            }
            .sensoryFeedback(.success, trigger: didSaveSuccessfully)
            .onAppear {
                bannerText = initialGuidanceText
            }
            .onDisappear { isCancelled = true }
            .task {
                await autoDetectCookieLoop()
            }
        }
    }

    private var guidanceBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isSaving ? "checkmark.shield" : "info.circle")
                .font(.footnote)
                .foregroundStyle(isSaving ? palette.ok : palette.accent)
                .padding(.top, 2)
            Text(bannerText)
                .font(.footnote)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(palette.subtle)
        .overlay(alignment: .bottom) {
            Divider().overlay(palette.border)
        }
    }

    private var initialGuidanceText: String {
        if isBilibili {
            return "在下方使用手机号验证码或密码登录 B站，检测到登录凭证（SESSDATA）后会自动加密保存。"
        }
        if preset.site == LoginViewModel.fanqiePreset.site {
            return verificationURL == nil
                ? "双指放大网页，点右上角的「登录」。登录后会自动核对账号，也可以点「完成」。"
                : "请亲自完成安全验证。看到书架后，点右上角的「完成」重新读取。"
        }
        if preset.site == "tencent.com" {
            return "微信视频号需借腾讯元宝网页解析。用手机号或 QQ 登录一次，登录完成后会自动保存。"
        }
        if verificationURL != nil {
            return "请亲自完成安全验证，再点右上角的「完成」。"
        }
        if keyCookieNames.isEmpty {
            return "在下方完成登录或网页验证后，点击右上角「完成」即可加密保存该站点的 Cookie。"
        }
        return "在下方正常登录，检测到登录状态后会自动保存；如未自动关闭，请点击右上角「完成」。"
    }

    private func autoDetectCookieLoop() async {
        guard verificationURL == nil, !keyCookieNames.isEmpty else { return }
        while !Task.isCancelled && !didSaveSuccessfully {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, !isSaving, !didSaveSuccessfully else { continue }
            let cookies = await webController.fetchAllCookies()
            if isBilibili {
                if LoginViewModel.buildBiliCookieHeader(from: cookies) != nil {
                    bannerText = "已检测到 B站登录，正在加密保存…"
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    await saveCookies(manual: false)
                }
            } else {
                let grouped = LoginViewModel.filterAndGroupCookies(
                    cookies,
                    forDomains: LoginViewModel.domains(for: preset.site)
                )
                let login = LoginViewModel.keyLoginValues(in: grouped, site: preset.site)
                if !login.isEmpty, login != refusedLogin {
                    bannerText = "已检测到 \(preset.displayName) 登录，正在加密保存…"
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    await saveCookies(manual: false)
                }
            }
        }
    }

    private func finish() {
        guard !isCancelled else { return }
        didSaveSuccessfully = true
        dismiss()
        onFinish?()
    }

    private func saveCookies(manual: Bool) async {
        guard !isSaving, !isCancelled else { return }
        isSaving = true
        defer { isSaving = false }

        let cookies = await webController.fetchAllCookies()
        if isBilibili {
            guard let header = LoginViewModel.buildBiliCookieHeader(from: cookies) else {
                if manual {
                    bannerText = "尚未检测到 B站登录凭证（SESSDATA），请先完成登录后再点「完成」。"
                }
                return
            }
            bannerText = "正在保存 B站登录信息…"
            do {
                try await viewModel.saveBiliWebCookies(header)
                if viewModel.biliAccount.loggedIn {
                    finish()
                } else {
                    bannerText = viewModel.biliAccount.errorMessage ?? "保存失败，请确认已完成登录"
                }
            } catch {
                bannerText = "保存失败：\(error.localizedDescription)"
            }
            return
        }

        let site = await webController.browserSite(for: preset) ?? ""
        let domains = LoginViewModel.domains(for: site)
        let grouped = LoginViewModel.filterAndGroupCookies(cookies, forDomains: domains) // nothing for an empty site
        let login = LoginViewModel.keyLoginValues(in: grouped, site: preset.site)
        let hasRequired = keyCookieNames.isEmpty || !login.isEmpty
        if verificationURL != nil {
            guard !webController.currentHost.isEmpty else {
                bannerText = "网页还没有打开，请检查网络，刷新后再试"
                return
            }
            if let onVerified {
                do {
                    try await onVerified(LoginViewModel.filterAndGroupCookies(
                        cookies, forDomains: LoginViewModel.humanCheckDomains(for: preset.site)))
                    finish()
                } catch {
                    bannerText = error.localizedDescription
                }
                return
            }
            guard hasRequired else { return finish() }
        }
        guard !grouped.isEmpty && hasRequired else {
            if manual {
                bannerText = "尚未检测到 \(preset.displayName) 的有效登录 Cookie，请先完成登录再点「完成」。"
            }
            return
        }

        guard !isCancelled else { return }
        if LoginViewModel.isVerifiedBeforeSaving(site) {
            bannerText = "正在向 \(preset.displayName) 确认登录…"
            do {
                try await viewModel.saveVerifiedCookies(for: preset, cookiesByDomain: grouped)
                finish()
            } catch {
                refusedLogin = login
                bannerText = error.localizedDescription
            }
            return
        }

        bannerText = "正在加密保存 \(preset.displayName) 的 Cookie…"
        do {
            try await viewModel.saveSiteCookies(site: site, cookiesByDomain: grouped)
            let check = await viewModel.testLogin(site: site)
            if check.state == .bad {
                bannerText = "\(preset.displayName) 提示尚未完成登录（\(check.text)），请确认页面验证后再点「完成」。"
                return
            }
            switch check.state {
            case .ok:
                viewModel.statusMessage = "\(preset.displayName) 登录成功，已加密保存"
            case .saved:
                viewModel.statusMessage = "\(preset.displayName) Cookie 已加密保存"
            case .bad:
                break
            }
            viewModel.errorMessage = nil
            finish()
        } catch {
            bannerText = "保存失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - WKWebView Controller & Representable

@Observable
@MainActor
private final class WebLoginController {
    weak var webView: WKWebView?
    var canGoBack: Bool = false
    var isLoading: Bool = false
    var estimatedProgress: Double = 0
    var currentHost: String = ""

    func load(url: URL) {
        webView?.load(URLRequest(url: url))
    }

    func goBack() {
        webView?.goBack()
    }

    /// A page that never opened, for example offline, has nothing to reload.
    func reload(orOpen url: URL) {
        if webView?.url == nil { load(url: url) } else { webView?.reload() }
    }

    func fetchAllCookies() async -> [HTTPCookie] {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else {
            return []
        }
        return await withCheckedContinuation { continuation in
            store.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    func browserSite(for preset: WebLoginSitePreset) async -> String? {
        guard let store = webView?.configuration.websiteDataStore else { return nil }
        return LoginViewModel.browserSite(for: preset, in: await store.siteNames())
    }

    func clearLogin(for preset: WebLoginSitePreset) async {
        guard let store = webView?.configuration.websiteDataStore, let site = await browserSite(for: preset) else { return }
        await BrowserLoginScope.only(LoginViewModel.browserDomains(for: site)).clear(in: store)
    }
}

extension WKWebsiteDataStore {
    func siteNames() async -> [String] {
        await dataRecords(ofTypes: Self.allWebsiteDataTypes()).map { $0.displayName.lowercased() }
    }
}

extension BrowserLoginScope {
    @MainActor
    func clearAppBrowser() async {
        guard AppLaunchMode.current == .live else { return } // tests use a store of their own
        await clear(in: .default())
    }

    /// Some sites also keep their login in local storage, so cookies alone are not enough.
    @MainActor
    func clear(in store: WKWebsiteDataStore) async {
        for cookie in await store.httpCookieStore.allCookies() where contains(cookie.domain) {
            await store.httpCookieStore.deleteCookie(cookie)
        }
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types).filter { contains($0.displayName) }
        await store.removeData(ofTypes: types, for: records)
    }
}

private struct WebLoginWebView: UIViewRepresentable {
    let initialURL: URL
    let presetToClear: WebLoginSitePreset?
    let usesDesktopPage: Bool
    let controller: WebLoginController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = AppLaunchMode.current == .live ? .default() : .nonPersistent()
        config.allowsInlineMediaPlayback = true
        if usesDesktopPage { config.defaultWebpagePreferences.preferredContentMode = .desktop }
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.observe(webView)
        controller.webView = webView

        if let presetToClear {
            let url = initialURL
            Task { @MainActor in
                await controller.clearLogin(for: presetToClear)
                webView.load(URLRequest(url: url))
            }
        } else {
            webView.load(URLRequest(url: initialURL))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stopObserving()
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let controller: WebLoginController
        private var observations: [NSKeyValueObservation] = []

        init(controller: WebLoginController) {
            self.controller = controller
        }

        func observe(_ webView: WKWebView) {
            observations = [
                webView.observe(\.canGoBack, options: [.initial, .new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.canGoBack = wv.canGoBack }
                },
                webView.observe(\.isLoading, options: [.initial, .new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.isLoading = wv.isLoading }
                },
                webView.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.estimatedProgress = wv.estimatedProgress }
                },
                webView.observe(\.url, options: [.initial, .new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.currentHost = wv.url?.host ?? "" }
                }
            ]
        }

        func stopObserving() {
            observations.removeAll()
        }

        /// Blocks app-launch custom schemes (e.g. `bilibili://`, `snssdk://`, `intent://`) so login stays in WebView.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let scheme = navigationAction.request.url?.scheme?.lowercased() else {
                decisionHandler(.allow)
                return
            }
            let allowedSchemes: Set<String> = ["http", "https", "about", "data", "blob"]
            decisionHandler(allowedSchemes.contains(scheme) ? .allow : .cancel)
        }

        /// Keeps `window.open` popups (e.g. OAuth flows) inside the login view rather than failing silently.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}
