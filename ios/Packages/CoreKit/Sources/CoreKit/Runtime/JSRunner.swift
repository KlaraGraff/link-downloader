import Foundation
import JavaScriptCore
import os
#if canImport(WebKit)
import WebKit
#endif

public enum JSRunnerError: Error, Sendable, Equatable, LocalizedError {
    case emptyResult
    case timedOut(TimeInterval)
    case evaluationFailed(String)
    case fallbackUnavailable

    public var errorDescription: String? {
        switch self {
        case .emptyResult:
            return "JavaScript 执行未返回结果"
        case .timedOut(let sec):
            return "JavaScript 执行超时（\(Int(sec)) 秒）"
        case .evaluationFailed(let msg):
            return "JavaScript 执行失败：\(msg)"
        case .fallbackUnavailable:
            return "隐藏 WKWebView 后备执行器不可用"
        }
    }
}

/// Evaluates YouTube JS challenge scripts (`android_bridge.v8_script`) off the main thread on a dedicated serial
/// `JavaScriptCore` queue with a fresh `JSVirtualMachine` + `JSContext` per run (immediately released to reclaim
/// 2–3 MB player script memory), enforcing a timeout and providing an optional hidden `WKWebView` JIT fallback.
public final class JSRunner: @unchecked Sendable {
    private static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "JSRunner")

    private let queue = DispatchQueue(
        label: "io.github.klaragraff.linkdownloader.jsrunner",
        qos: .userInitiated
    )
    private let defaultTimeoutSeconds: TimeInterval
    private let enableWebViewFallback: Bool
    private let lastDurationLock = NSLock()
    private var _lastDurationMs: Int = 0

    public init(defaultTimeoutSeconds: TimeInterval = 120, enableWebViewFallback: Bool = false) {
        self.defaultTimeoutSeconds = max(1, defaultTimeoutSeconds)
        self.enableWebViewFallback = enableWebViewFallback
    }

    public var lastDurationMs: Int {
        lastDurationLock.lock()
        defer { lastDurationLock.unlock() }
        return _lastDurationMs
    }

    public func isAvailable() -> Bool {
        true
    }

    /// Evaluates `script` and returns its string result (last expression value).
    public func evaluate(_ script: String, timeoutSeconds: TimeInterval? = nil) async throws -> String {
        let timeout = max(1, timeoutSeconds ?? defaultTimeoutSeconds)
        let started = CFAbsoluteTimeGetCurrent()
        do {
            let output = try await evaluateInJavaScriptCore(script, timeoutSeconds: timeout)
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
            recordDuration(elapsedMs)
            Self.logger.info("JSC evaluated \(script.utf8.count / 1024) KB in \(elapsedMs) ms")
            return output
        } catch {
            guard enableWebViewFallback else {
                throw error
            }
            Self.logger.warning("JSC failed (\(error.localizedDescription)); trying hidden WKWebView fallback")
            let output = try await evaluateInHiddenWebView(script, timeoutSeconds: timeout)
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
            recordDuration(elapsedMs)
            Self.logger.info("WKWebView JS fallback evaluated \(script.utf8.count / 1024) KB in \(elapsedMs) ms")
            return output
        }
    }

    /// Explicitly evaluates a script in a hidden `WKWebView` (has WebContent JIT on iOS devices).
    public func evaluateInHiddenWebView(_ script: String, timeoutSeconds: TimeInterval? = nil) async throws -> String {
        #if canImport(WebKit)
        let timeout = max(1, timeoutSeconds ?? defaultTimeoutSeconds)
        return try await HiddenWebViewJSEvaluator.evaluate(script: script, timeoutSeconds: timeout)
        #else
        throw JSRunnerError.fallbackUnavailable
        #endif
    }

    private func recordDuration(_ ms: Int) {
        lastDurationLock.lock()
        _lastDurationMs = ms
        lastDurationLock.unlock()
    }

    private func evaluateInJavaScriptCore(_ script: String, timeoutSeconds: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeOnceGate<String>(continuation: continuation)

            let timeoutWork = DispatchWorkItem {
                gate.resume(with: .failure(JSRunnerError.timedOut(timeoutSeconds)))
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + timeoutSeconds,
                execute: timeoutWork
            )

            queue.async {
                let result: Result<String, Error> = autoreleasepool {
                    guard let vm = JSVirtualMachine(),
                          let ctx = JSContext(virtualMachine: vm) else {
                        return .failure(JSRunnerError.evaluationFailed("无法创建 JSVirtualMachine / JSContext"))
                    }
                    var exceptionMessage: String?
                    ctx.exceptionHandler = { _, exc in
                        exceptionMessage = exc?.toString() ?? "Unknown JavaScript exception"
                    }

                    let value = ctx.evaluateScript(script)
                    if let exceptionMessage {
                        return .failure(JSRunnerError.evaluationFailed(exceptionMessage))
                    }
                    guard let value, !value.isUndefined, !value.isNull else {
                        return .failure(JSRunnerError.emptyResult)
                    }
                    guard let str = value.toString(), !str.isEmpty else {
                        return .failure(JSRunnerError.emptyResult)
                    }
                    return .success(str)
                }

                timeoutWork.cancel()
                gate.resume(with: result)
            }
        }
    }
}

private final class ResumeOnceGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}

#if canImport(WebKit)
@MainActor
private enum HiddenWebViewJSEvaluator {
    static func evaluate(script: String, timeoutSeconds: TimeInterval) async throws -> String {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        defer {
            webView.stopLoading()
        }

        // Load a blank same-origin page so `callAsyncJavaScript` has a live JS environment.
        let loader = BlankPageLoader()
        webView.navigationDelegate = loader
        try await loader.loadBlank(in: webView)

        let wrappedBody = """
        return (function() {
            \(script)
        })();
        """

        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { @MainActor in
                let raw = try await webView.callAsyncJavaScript(
                    wrappedBody,
                    arguments: [:],
                    in: nil,
                    contentWorld: .page
                )
                if let str = raw as? String, !str.isEmpty {
                    return str
                }
                if let value = raw {
                    let text = String(describing: value)
                    if !text.isEmpty {
                        return text
                    }
                }
                throw JSRunnerError.emptyResult
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw JSRunnerError.timedOut(timeoutSeconds)
            }

            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }
}

@MainActor
private final class BlankPageLoader: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?

    func loadBlank(in webView: WKWebView) async throws {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            webView.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: URL(string: "https://localhost/"))
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        continuation?.resume()
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }
}
#endif
