import Foundation
import os
#if canImport(WebKit)
import WebKit
#endif

/// Hidden `WKWebView` page fetcher and media sniffer (PLAN.md §5.1 / §6; iOS counterpart of Android `PageFetcher.kt`).
/// WebKit requires main-thread creation and callbacks, while callers wait asynchronously off the main thread.
public final class PageFetcher: @unchecked Sendable {
    private static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "PageFetcher")

    static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    /// Default watch budget matching desktop `page_sniff.sniff_dynamic(max_wait=40)`.
    public static let defaultWatchTimeoutSeconds: TimeInterval = 40
    /// Quiet window after the last strong candidate arrives before exiting early.
    public static let defaultWatchQuietSeconds: TimeInterval = 4
    /// Minimum media file size considered a strong candidate (aligned with Python `sniffer.SMALL`).
    public static let defaultMinStrongMediaBytes: Int64 = 1_500_000

    private static let adPathRegex = try! NSRegularExpression(
        pattern: #"(?:^|[/._-])(?:ads?|advert|promo|preroll|pre-roll|trailer)(?:[/._-]|$)"#,
        options: [.caseInsensitive]
    )
    private static let placeholderStemRegex = try! NSRegularExpression(
        pattern: #"^(?:empty|blank|placeholder|dummy|noop|spacer)(?:[_-]?\d+)?$"#,
        options: [.caseInsensitive]
    )

    private let fetchGate = AsyncSerialGate()
    private let watchGate = AsyncSerialGate()

    #if canImport(WebKit)
    private let makeDataStore: @MainActor @Sendable () -> WKWebsiteDataStore
    private let makeProbeConfiguration: @Sendable () -> URLSessionConfiguration
    /// The pages that Douyin and Kuaishou lists are read from, in the same website data store.
    let posts: PostsPages

    public init(
        makeDataStore: @escaping @MainActor @Sendable () -> WKWebsiteDataStore = { .default() },
        makeProbeConfiguration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }
    ) {
        self.makeDataStore = makeDataStore
        self.makeProbeConfiguration = makeProbeConfiguration
        self.posts = PostsPages(makeDataStore: makeDataStore)
    }
    #else
    let posts = PostsPages()
    public init() {}
    #endif

    /// Returns true if the URL path looks like an ad or pre-roll clip.
    public static func isAdURL(_ urlString: String) -> Bool {
        let path = URL(string: urlString)?.path ?? urlString
        let range = NSRange(path.startIndex..<path.endIndex, in: path)
        return adPathRegex.firstMatch(in: path, range: range) != nil
    }

    /// Returns true if the URL path/filename looks like a placeholder or ad clip (e.g. `empty2.mp4`, `blank.mp4`, `/ads/...`).
    public static func isPlaceholderURL(_ urlString: String) -> Bool {
        if isAdURL(urlString) {
            return true
        }
        let path = URL(string: urlString)?.path ?? urlString
        let filename = path.split(separator: "/").last.map(String.init) ?? ""
        let stem: String
        if let dot = filename.lastIndex(of: ".") {
            stem = String(filename[..<dot])
        } else {
            stem = filename
        }
        guard !stem.isEmpty else { return false }
        let range = NSRange(stem.startIndex..<stem.endIndex, in: stem)
        return placeholderStemRegex.firstMatch(in: stem, range: range) != nil
    }

    /// Returns true if the URL points to an HLS (`.m3u8`) or DASH (`.mpd`) manifest.
    public static func isManifestURL(_ urlString: String) -> Bool {
        let ext = (URL(string: urlString)?.pathExtension ?? "").lowercased()
        return ext == "m3u8" || ext == "mpd"
    }

    /// Opens `url` in an offscreen `WKWebView` with desktop UA and polls until all `marks` appear in `outerHTML`.
    public func fetch(url: String, marks: [String], timeoutSeconds: TimeInterval = 12) async throws -> String? {
        guard let targetURL = URL(string: url),
              let scheme = targetURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }

        return try await fetchGate.withLock {
            #if canImport(WebKit)
            return try await MainActor.run {
                // Keep creation/destruction strictly on @MainActor while awaiting inside an async Task.
                PageFetchSession(url: targetURL, marks: marks, timeoutSeconds: timeoutSeconds, dataStore: self.makeDataStore())
            }.run()
            #else
            return nil
            #endif
        }
    }

    /// Opens `url` in a muted offscreen `WKWebView`, injects JS hooks on `fetch` / `XMLHttpRequest` / `<video>`,
    /// runs `autoplayScript`, and returns `{title, url, html, ua, drm, hits: [{url, referer}]}` JSON.
    /// Early-exits only after a strong candidate (non-placeholder manifest or media >= `minStrongMediaBytes`)
    /// has been quiet for `quietSeconds`; otherwise waits up to `timeoutSeconds` and returns candidates ranked best-first.
    public func watch(
        url: String,
        autoplayScript: String,
        timeoutSeconds: TimeInterval = PageFetcher.defaultWatchTimeoutSeconds,
        quietSeconds: TimeInterval = PageFetcher.defaultWatchQuietSeconds,
        minStrongMediaBytes: Int64 = PageFetcher.defaultMinStrongMediaBytes
    ) async throws -> String {
        guard let targetURL = URL(string: url),
              let scheme = targetURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return Self.emptyWatchJSON(url: url)
        }

        return try await watchGate.withLock {
            if Task.isCancelled {
                return Self.emptyWatchJSON(url: url)
            }
            #if canImport(WebKit)
            let session = await MainActor.run {
                PageWatchSession(
                    dataStore: self.makeDataStore(),
                    probeConfiguration: self.makeProbeConfiguration(),
                    url: targetURL,
                    autoplayScript: autoplayScript,
                    timeoutSeconds: timeoutSeconds,
                    quietSeconds: quietSeconds,
                    minStrongMediaBytes: minStrongMediaBytes
                )
            }
            return await session.run()
            #else
            return Self.emptyWatchJSON(url: url)
            #endif
        }
    }

    static func emptyWatchJSON(url: String) -> String {
        let payload: [String: Any] = [
            "title": "",
            "url": url,
            "html": "",
            "ua": desktopUserAgent,
            "drm": false,
            "hits": []
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"title\":\"\",\"url\":\"\",\"html\":\"\",\"ua\":\"\",\"drm\":false,\"hits\":[]}"
        }
        return str
    }

    /// Document-start hook script injected into all frames to capture media URLs and DRM requests on iOS
    /// (since WKWebView cannot intercept arbitrary network requests like Android `shouldInterceptRequest`).
    public static let mediaHookScript: String = #"""
    (() => {
      if (window.__ldMediaHookInstalled) return;
      window.__ldMediaHookInstalled = true;
      const MEDIA_RE = /\.(m3u8|mpd|mp4|m4v|webm|flv|mov|mkv)(\?|#|$)/i;
      const SKIP_SEG_RE = /\.(ts|m4s|m4f|cmfv|cmfa|aac|key|vtt)(\?|#|$)/i;
      const DRM_RE = /(widevine|playready|fairplay|\/license|licen[cs]e[_-]?server|\/drm[\/?]|getlicense)/i;
      const seen = new Set();

      const report = (kind, rawUrl) => {
        try {
          if (!rawUrl || typeof rawUrl !== 'string') return;
          if (rawUrl.startsWith('blob:') || rawUrl.startsWith('data:')) return;
          const abs = new URL(rawUrl, location.href).href;
          if (kind === 'drm') {
            window.webkit?.messageHandlers?.ldMediaWatch?.postMessage({ type: 'drm', url: abs });
            return;
          }
          if (SKIP_SEG_RE.test(abs)) return;
          if (!MEDIA_RE.test(abs) && kind !== 'video') return;
          if (seen.has(abs) || seen.size >= 60) return;
          seen.add(abs);
          window.webkit?.messageHandlers?.ldMediaWatch?.postMessage({
            type: 'hit',
            url: abs,
            referer: location.href
          });
        } catch (_) {}
      };

      const origFetch = window.fetch;
      if (typeof origFetch === 'function') {
        window.fetch = function(input, init) {
          try {
            const u = typeof input === 'string'
              ? input
              : (input && (input.url || input.href) ? String(input.url || input.href) : '');
            if (u) {
              if (DRM_RE.test(u)) report('drm', u);
              else if (MEDIA_RE.test(u)) report('fetch', u);
            }
          } catch (_) {}
          return origFetch.apply(this, arguments);
        };
      }

      const origOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url) {
        try {
          const u = typeof url === 'string' ? url : (url && url.href ? String(url.href) : '');
          if (u) {
            if (DRM_RE.test(u)) report('drm', u);
            else if (MEDIA_RE.test(u)) report('xhr', u);
          }
        } catch (_) {}
        return origOpen.apply(this, arguments);
      };

      if (navigator && typeof navigator.requestMediaKeySystemAccess === 'function') {
        const origEme = navigator.requestMediaKeySystemAccess.bind(navigator);
        navigator.requestMediaKeySystemAccess = function() {
          report('drm', location.href);
          return origEme.apply(navigator, arguments);
        };
      }

      const scanMedia = () => {
        try {
          document.querySelectorAll('video, audio, source').forEach(el => {
            const src = el.currentSrc || el.src || el.getAttribute('src') || '';
            if (src) report('video', src);
            if (el.tagName === 'VIDEO' || el.tagName === 'AUDIO') {
              try { el.muted = true; el.volume = 0; } catch (_) {}
            }
          });
        } catch (_) {}
      };

      const desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
      if (desc && desc.set) {
        Object.defineProperty(HTMLMediaElement.prototype, 'src', {
          configurable: true,
          get: desc.get,
          set: function(v) {
            if (typeof v === 'string') report('video', v);
            return desc.set.call(this, v);
          }
        });
      }

      const mo = new MutationObserver(scanMedia);
      const startObserve = () => {
        if (document.documentElement) {
          mo.observe(document.documentElement, { subtree: true, childList: true, attributes: true, attributeFilter: ['src'] });
          scanMedia();
        }
      };
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', startObserve, { once: true });
      } else {
        startObserve();
      }
      setInterval(scanMedia, 1500);
    })();
    """#

    /// Probes `Content-Length` (or `Content-Range` total) off the main thread without downloading the body.
    static func probeContentLength(url urlString: String, referer: String, session: URLSession) async -> Int64? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }

        func parseTotalBytes(_ response: HTTPURLResponse) -> Int64? {
            if let range = response.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/") {
                let totalPart = range[range.index(after: slash)...].trimmingCharacters(in: .whitespaces)
                if let total = Int64(totalPart), total > 0 {
                    return total
                }
            }
            if let cl = response.value(forHTTPHeaderField: "Content-Length"),
               let len = Int64(cl.trimmingCharacters(in: .whitespaces)), len > 0 {
                return len
            }
            if response.expectedContentLength > 0 {
                return response.expectedContentLength
            }
            return nil
        }

        var headReq = URLRequest(url: url, timeoutInterval: 4)
        headReq.httpMethod = "HEAD"
        if !referer.isEmpty {
            headReq.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let (_, resp) = try? await session.data(for: headReq),
           let http = resp as? HTTPURLResponse,
           http.statusCode < 400,
           let bytes = parseTotalBytes(http) {
            return bytes
        }

        var rangeReq = URLRequest(url: url, timeoutInterval: 4)
        rangeReq.httpMethod = "GET"
        rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        if !referer.isEmpty {
            rangeReq.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let (_, resp) = try? await session.bytes(for: rangeReq),
           let http = resp as? HTTPURLResponse,
           http.statusCode < 400 {
            return parseTotalBytes(http)
        }
        return nil
    }
}

/// Candidate captured during `PageFetcher.watch`, scored so manifests and large media outrank tiny/placeholder files.
public struct MediaSniffCandidate: Sendable, Equatable {
    public let key: String
    public let url: String
    public let referer: String
    public let order: Int
    public let isManifest: Bool
    public let isPlaceholder: Bool
    public var contentLength: Int64?

    public init(
        key: String,
        url: String,
        referer: String,
        order: Int,
        isManifest: Bool? = nil,
        isPlaceholder: Bool? = nil,
        contentLength: Int64? = nil
    ) {
        self.key = key
        self.url = url
        self.referer = referer
        self.order = order
        self.isManifest = isManifest ?? PageFetcher.isManifestURL(url)
        self.isPlaceholder = isPlaceholder ?? PageFetcher.isPlaceholderURL(url)
        self.contentLength = contentLength
    }

    public func isStrong(minStrongBytes: Int64 = PageFetcher.defaultMinStrongMediaBytes) -> Bool {
        guard !isPlaceholder else { return false }
        if isManifest { return true }
        if let len = contentLength, len >= minStrongBytes {
            return true
        }
        return false
    }

    public func isSmall(minStrongBytes: Int64 = PageFetcher.defaultMinStrongMediaBytes) -> Bool {
        if isPlaceholder { return true }
        if isManifest { return false }
        if let len = contentLength, len > 0 && len < minStrongBytes {
            return true
        }
        return false
    }

    private func kindRank(minStrongBytes: Int64) -> Int {
        if isManifest { return 0 }
        if let len = contentLength, len >= minStrongBytes { return 1 }
        if (contentLength ?? 0) == 0 { return 2 }
        return 3
    }

    public static func ranked(
        _ candidates: [MediaSniffCandidate],
        minStrongBytes: Int64 = PageFetcher.defaultMinStrongMediaBytes
    ) -> [MediaSniffCandidate] {
        candidates.sorted { lhs, rhs in
            if lhs.isPlaceholder != rhs.isPlaceholder { return !lhs.isPlaceholder }
            let lhsSmall = lhs.isSmall(minStrongBytes: minStrongBytes)
            let rhsSmall = rhs.isSmall(minStrongBytes: minStrongBytes)
            if lhsSmall != rhsSmall { return !lhsSmall }
            let lhsKind = lhs.kindRank(minStrongBytes: minStrongBytes)
            let rhsKind = rhs.kindRank(minStrongBytes: minStrongBytes)
            if lhsKind != rhsKind { return lhsKind < rhsKind }
            let lhsLen = lhs.contentLength ?? 0
            let rhsLen = rhs.contentLength ?? 0
            if lhsLen != rhsLen { return lhsLen > rhsLen }
            return lhs.order < rhs.order
        }
    }
}

private actor AsyncSerialGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    private func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    private func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            let next = waiters.removeFirst()
            next.resume()
        }
    }
}

#if canImport(WebKit)
@MainActor
private final class PageFetchSession: NSObject, WKNavigationDelegate {
    private let url: URL
    private let marks: [String]
    private let timeoutSeconds: TimeInterval
    private var webView: WKWebView?
    private var finishedNavigation = false

    private let dataStore: WKWebsiteDataStore

    init(url: URL, marks: [String], timeoutSeconds: TimeInterval, dataStore: WKWebsiteDataStore) {
        self.dataStore = dataStore
        self.url = url
        self.marks = marks.filter { !$0.isEmpty }
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    func run() async throws -> String? {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        wv.customUserAgent = PageFetcher.desktopUserAgent
        wv.navigationDelegate = self
        self.webView = wv
        defer {
            wv.stopLoading()
            wv.navigationDelegate = nil
            self.webView = nil
        }

        wv.load(URLRequest(url: url, timeoutInterval: timeoutSeconds))

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        try? await Task.sleep(nanoseconds: 600_000_000)

        while Date() < deadline && !Task.isCancelled {
            if let html = try? await wv.evaluateJavaScript("document.documentElement ? document.documentElement.outerHTML : ''") as? String,
               !html.isEmpty {
                if marks.isEmpty {
                    if finishedNavigation {
                        return html
                    }
                } else {
                    let targetMarks = marks
                    let allMatched = await Task.detached(priority: .utility) {
                        targetMarks.allSatisfy { html.contains($0) }
                    }.value
                    if allMatched {
                        return html
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }

        if marks.isEmpty,
           let html = try? await wv.evaluateJavaScript("document.documentElement ? document.documentElement.outerHTML : ''") as? String,
           !html.isEmpty {
            return html
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishedNavigation = true
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let scheme = navigationAction.request.url?.scheme?.lowercased(),
           scheme != "http" && scheme != "https" && scheme != "about" {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

@MainActor
private final class PageWatchSession: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private let url: URL
    private let autoplayScript: String
    private let timeoutSeconds: TimeInterval
    private let quietSeconds: TimeInterval
    private let minStrongMediaBytes: Int64

    private var candidatesByKey: [String: MediaSniffCandidate] = [:]
    private var nextOrder = 0
    private var lastStrongHitAt: Date?
    private var detectedDRM = false
    private var isFinished = false
    private var probeTasks: [String: Task<Void, Never>] = [:]
    private let probeSession: URLSession
    private let dataStore: WKWebsiteDataStore

    init(
        dataStore: WKWebsiteDataStore,
        probeConfiguration: URLSessionConfiguration,
        url: URL,
        autoplayScript: String,
        timeoutSeconds: TimeInterval,
        quietSeconds: TimeInterval,
        minStrongMediaBytes: Int64
    ) {
        self.url = url
        self.dataStore = dataStore
        probeConfiguration.timeoutIntervalForRequest = 4
        probeConfiguration.timeoutIntervalForResource = 5
        self.probeSession = URLSession(configuration: probeConfiguration)
        self.autoplayScript = autoplayScript
        self.timeoutSeconds = max(1, timeoutSeconds)
        self.quietSeconds = max(0.5, quietSeconds)
        self.minStrongMediaBytes = max(1, minStrongMediaBytes)
    }

    func run() async -> String {
        let controller = WKUserContentController()
        let hook = WKUserScript(
            source: PageFetcher.mediaHookScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        controller.addUserScript(hook)

        if !autoplayScript.isEmpty {
            let autoLoop = """
            (() => {
              let n = 0;
              const t = setInterval(() => {
                try { \(autoplayScript); } catch (_) {}
                if (++n > 15) clearInterval(t);
              }, 1500);
            })();
            """
            controller.addUserScript(
                WKUserScript(source: autoLoop, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
            )
        }
        controller.add(self, name: "ldMediaWatch")

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.websiteDataStore = dataStore
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        wv.customUserAgent = PageFetcher.desktopUserAgent
        wv.navigationDelegate = self
        defer {
            isFinished = true
            for task in probeTasks.values {
                task.cancel()
            }
            probeTasks.removeAll()
            probeSession.invalidateAndCancel()
            wv.stopLoading()
            wv.navigationDelegate = nil
            controller.removeScriptMessageHandler(forName: "ldMediaWatch")
        }

        wv.load(URLRequest(url: url, timeoutInterval: timeoutSeconds))

        let start = Date()
        let initialSleep = min(2.5, max(0.25, timeoutSeconds / 5.0))
        let pollInterval = min(1.5, max(0.2, quietSeconds / 2.0))
        try? await Task.sleep(nanoseconds: UInt64(initialSleep * 1_000_000_000))

        while Date().timeIntervalSince(start) < timeoutSeconds && !Task.isCancelled {
            let hasStrong = candidatesByKey.values.contains { $0.isStrong(minStrongBytes: minStrongMediaBytes) }
            if hasStrong, let lastStrongHitAt, Date().timeIntervalSince(lastStrongHitAt) >= quietSeconds {
                break
            }
            if !autoplayScript.isEmpty {
                _ = try? await wv.evaluateJavaScript(autoplayScript)
            }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }

        if Task.isCancelled {
            return PageFetcher.emptyWatchJSON(url: url.absoluteString)
        }

        let snapshotJS = """
        JSON.stringify({
          title: document.title || '',
          url: location.href || '',
          ua: navigator.userAgent || '',
          html: (document.documentElement ? document.documentElement.outerHTML : '').slice(0, 3000000)
        })
        """
        let rawSnap = (try? await wv.evaluateJavaScript(snapshotJS) as? String) ?? "{}"
        let fallbackURL = url.absoluteString
        let isDRM = detectedDRM
        let minBytes = minStrongMediaBytes
        let rankedHits = MediaSniffCandidate
            .ranked(Array(candidatesByKey.values), minStrongBytes: minBytes)
            .map { ["url": $0.url, "referer": $0.referer] }

        return await Task.detached(priority: .utility) {
            var dict = (try? JSONSerialization.jsonObject(with: Data(rawSnap.utf8)) as? [String: Any]) ?? [:]
            if (dict["url"] as? String)?.isEmpty ?? true {
                dict["url"] = fallbackURL
            }
            dict["drm"] = isDRM
            dict["hits"] = rankedHits

            guard let data = try? JSONSerialization.data(withJSONObject: dict),
                  let json = String(data: data, encoding: .utf8) else {
                return PageFetcher.emptyWatchJSON(url: fallbackURL)
            }
            return json
        }.value
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !isFinished,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else {
            return
        }
        if type == "drm" {
            detectedDRM = true
            return
        }
        if type == "hit", let hitURL = body["url"] as? String, !hitURL.isEmpty {
            let referer = (body["referer"] as? String) ?? url.absoluteString
            let key: String
            if let parsed = URL(string: hitURL) {
                key = "\(parsed.host ?? "")\(parsed.path)"
            } else {
                key = hitURL
            }
            guard candidatesByKey[key] == nil, candidatesByKey.count < 60 else {
                return
            }
            let candidate = MediaSniffCandidate(
                key: key,
                url: hitURL,
                referer: referer,
                order: nextOrder
            )
            nextOrder += 1
            candidatesByKey[key] = candidate
            if candidate.isStrong(minStrongBytes: minStrongMediaBytes) {
                lastStrongHitAt = Date()
            } else if !candidate.isManifest && !candidate.isPlaceholder {
                let session = probeSession
                let minBytes = minStrongMediaBytes
                probeTasks[key] = Task.detached(priority: .utility) { [weak self] in
                    let bytes = await PageFetcher.probeContentLength(url: hitURL, referer: referer, session: session)
                    guard let bytes, !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self, !self.isFinished, var existing = self.candidatesByKey[key] else { return }
                        existing.contentLength = bytes
                        self.candidatesByKey[key] = existing
                        if existing.isStrong(minStrongBytes: minBytes) {
                            self.lastStrongHitAt = Date()
                        }
                    }
                }
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let scheme = navigationAction.request.url?.scheme?.lowercased(),
           scheme != "http" && scheme != "https" && scheme != "about" {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}
#endif
