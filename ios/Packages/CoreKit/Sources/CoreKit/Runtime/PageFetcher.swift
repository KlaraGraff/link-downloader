import Foundation
import os
#if canImport(WebKit)
import WebKit
#endif

/// Hidden `WKWebView` page fetcher and media sniffer (PLAN.md §5.1 / §6; iOS counterpart of Android `PageFetcher.kt`).
/// WebKit requires main-thread creation and callbacks, while callers wait asynchronously off the main thread.
public final class PageFetcher: @unchecked Sendable {
    private static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "PageFetcher")

    private static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private let fetchGate = AsyncSerialGate()
    private let watchGate = AsyncSerialGate()

    public init() {}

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
                PageFetchSession(url: targetURL, marks: marks, timeoutSeconds: timeoutSeconds)
            }.run()
            #else
            return nil
            #endif
        }
    }

    /// Opens `url` in a muted offscreen `WKWebView`, injects JS hooks on `fetch` / `XMLHttpRequest` / `<video>`,
    /// runs `autoplayScript`, and returns `{title, url, html, ua, drm, hits: [{url, referer}]}` JSON.
    public func watch(url: String, autoplayScript: String, timeoutSeconds: TimeInterval = 25) async throws -> String {
        guard let targetURL = URL(string: url),
              let scheme = targetURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return Self.emptyWatchJSON(url: url)
        }

        return try await watchGate.withLock {
            #if canImport(WebKit)
            let session = await MainActor.run {
                PageWatchSession(url: targetURL, autoplayScript: autoplayScript, timeoutSeconds: timeoutSeconds)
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
            const u = typeof input === 'string' ? input : (input && input.url ? input.url : '');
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
          if (typeof url === 'string') {
            if (DRM_RE.test(url)) report('drm', url);
            else if (MEDIA_RE.test(url)) report('xhr', url);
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

    init(url: URL, marks: [String], timeoutSeconds: TimeInterval) {
        self.url = url
        self.marks = marks.filter { !$0.isEmpty }
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    func run() async throws -> String? {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        wv.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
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

    private var hitsOrder: [String] = []
    private var hitsByKey: [String: [String: String]] = [:]
    private var lastHitAt: Date?
    private var detectedDRM = false

    init(url: URL, autoplayScript: String, timeoutSeconds: TimeInterval) {
        self.url = url
        self.autoplayScript = autoplayScript
        self.timeoutSeconds = max(3, timeoutSeconds)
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
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        wv.navigationDelegate = self
        defer {
            wv.stopLoading()
            wv.navigationDelegate = nil
            controller.removeScriptMessageHandler(forName: "ldMediaWatch")
        }

        wv.load(URLRequest(url: url, timeoutInterval: timeoutSeconds))

        let start = Date()
        try? await Task.sleep(nanoseconds: 2_500_000_000)

        while Date().timeIntervalSince(start) < timeoutSeconds && !Task.isCancelled {
            if let lastHitAt, !hitsOrder.isEmpty, Date().timeIntervalSince(lastHitAt) > 4.0 {
                break
            }
            if !autoplayScript.isEmpty {
                _ = try? await wv.evaluateJavaScript(autoplayScript)
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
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
        let hits = hitsOrder.compactMap { hitsByKey[$0] }

        return await Task.detached(priority: .utility) {
            var dict = (try? JSONSerialization.jsonObject(with: Data(rawSnap.utf8)) as? [String: Any]) ?? [:]
            if (dict["url"] as? String)?.isEmpty ?? true {
                dict["url"] = fallbackURL
            }
            dict["drm"] = isDRM
            dict["hits"] = hits

            guard let data = try? JSONSerialization.data(withJSONObject: dict),
                  let json = String(data: data, encoding: .utf8) else {
                return PageFetcher.emptyWatchJSON(url: fallbackURL)
            }
            return json
        }.value
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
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
            if hitsByKey[key] == nil && hitsOrder.count < 60 {
                hitsOrder.append(key)
                hitsByKey[key] = ["url": hitURL, "referer": referer]
                lastHitAt = Date()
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
