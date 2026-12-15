import Foundation

/// Concrete `AuthService` bridging Bilibili login, QR polling, site cookies, and login verification
/// to embedded Python (`ios_bridge.py` → `android_bridge.py`).
public final class PythonAuthService: AuthService, @unchecked Sendable {
    private let runtime: any PythonRuntime

    public init(runtime: any PythonRuntime) {
        self.runtime = runtime
    }

    public func biliStatus() async -> BiliAccountStatus {
        guard let raw = try? await runtime.call(function: PythonBridgeFunction.biliStatus, argsJSON: "{}"),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.biliStatus) else {
            return BiliAccountStatus(loggedIn: false)
        }
        return Self.decodeBiliStatus(dict)
    }

    public func startBiliQR(outputPNGURL: URL) async throws -> URL {
        let args = try PythonBridgeJSON.encode(["out_png": outputPNGURL.path])
        let raw = try await runtime.call(function: PythonBridgeFunction.qrStart, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.qrStart)
        if let err = dict["error"] as? String, !err.isEmpty {
            throw PythonBridgeError.remoteError(code: "qr_start", message: err)
        }
        return outputPNGURL
    }

    public func pollBiliQR() async -> QRLoginPollStatus {
        guard let raw = try? await runtime.call(function: PythonBridgeFunction.qrPoll, argsJSON: "{}"),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.qrPoll) else {
            return QRLoginPollStatus(state: .error, message: "轮询二维码状态失败")
        }
        let statusRaw = (dict["status"] as? String) ?? "error"
        let state = QRLoginPollState(rawValue: statusRaw) ?? .error
        let message = (dict["msg"] as? String) ?? ""
        let account: BiliAccountStatus? = (state == .success) ? Self.decodeBiliStatus(dict) : nil
        return QRLoginPollStatus(state: state, message: message, account: account)
    }

    public func saveBiliCookies(cookieHeader: String) async throws -> BiliAccountStatus {
        let args = try PythonBridgeJSON.encode(["cookie_header": cookieHeader])
        let raw = try await runtime.call(function: PythonBridgeFunction.saveBilibiliCookies, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.saveBilibiliCookies)
        let status = Self.decodeBiliStatus(dict)
        if !status.loggedIn, let err = status.errorMessage, !err.isEmpty {
            throw PythonBridgeError.remoteError(code: "bili_login", message: err)
        }
        return status
    }

    public func logoutBili() async -> BiliAccountStatus {
        guard let raw = try? await runtime.call(function: PythonBridgeFunction.biliLogout, argsJSON: "{}"),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.biliLogout) else {
            return BiliAccountStatus(loggedIn: false)
        }
        return Self.decodeBiliStatus(dict)
    }

    public func cookieSites() async -> [CookieSiteStatus] {
        guard let raw = try? await runtime.call(function: PythonBridgeFunction.cookiesStatus, argsJSON: "{}"),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.cookiesStatus) else {
            return []
        }
        return Self.decodeCookieSites(dict)
    }

    public func importCookiesFile(at fileURL: URL) async throws -> [String] {
        let args = try PythonBridgeJSON.encode(["src_path": fileURL.path])
        let raw = try await runtime.call(function: PythonBridgeFunction.cookiesImport, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.cookiesImport)
        if let err = dict["error"] as? String, !err.isEmpty {
            throw PythonBridgeError.remoteError(code: "cookies_import", message: err)
        }
        return (dict["imported"] as? [String]) ?? []
    }

    public func saveSiteCookies(site: String, cookiesByDomain: [String: [String: String]]) async throws -> [CookieSiteStatus] {
        let args = try PythonBridgeJSON.encode([
            "site": site,
            "cookies_by_domain": cookiesByDomain
        ])
        let raw = try await runtime.call(function: PythonBridgeFunction.siteCookiesSave, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.siteCookiesSave)
        if let err = dict["error"] as? String, !err.isEmpty {
            throw PythonBridgeError.remoteError(code: "site_cookies_save", message: err)
        }
        return Self.decodeCookieSites(dict)
    }

    public func clearCookies(site: String?) async throws -> [CookieSiteStatus] {
        let args = try PythonBridgeJSON.encode(["site": site ?? ""])
        let raw = try await runtime.call(function: PythonBridgeFunction.cookiesClear, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.cookiesClear)
        return Self.decodeCookieSites(dict)
    }

    public func checkAllLogins(force: Bool) async -> [String: LoginCheckResult] {
        guard let args = try? PythonBridgeJSON.encode(["force": force]),
              let raw = try? await runtime.call(function: PythonBridgeFunction.loginsCheck, argsJSON: args),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.loginsCheck) else {
            return [:]
        }
        var results: [String: LoginCheckResult] = [:]
        for (site, entry) in dict {
            if let item = entry as? [String: Any] {
                results[site] = Self.decodeLoginCheck(item)
            }
        }
        return results
    }

    public func testLogin(site: String) async -> LoginCheckResult {
        guard let args = try? PythonBridgeJSON.encode(["site": site]),
              let raw = try? await runtime.call(function: PythonBridgeFunction.loginTest, argsJSON: args),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.loginTest) else {
            return LoginCheckResult(state: .saved, text: "无法检测登录状态", offline: true)
        }
        return Self.decodeLoginCheck(dict)
    }

    // MARK: - Decoders

    static func decodeBiliStatus(_ dict: [String: Any]) -> BiliAccountStatus {
        BiliAccountStatus(
            loggedIn: PythonBridgeJSON.boolValue(dict["logged_in"]) ?? false,
            name: (dict["name"] as? String) ?? "",
            isVIP: PythonBridgeJSON.boolValue(dict["vip"]) ?? false,
            vipLabel: (dict["vip_label"] as? String) ?? "",
            expired: PythonBridgeJSON.boolValue(dict["expired"]) ?? false,
            offline: PythonBridgeJSON.boolValue(dict["offline"]) ?? false,
            errorMessage: (dict["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    static func decodeCookieSites(_ dict: [String: Any]) -> [CookieSiteStatus] {
        let list = (dict["sites"] as? [[String: Any]]) ?? []
        return list.map { item in
            let site = (item["site"] as? String) ?? ""
            return CookieSiteStatus(
                site: site,
                displayName: (item["name"] as? String) ?? site,
                cookieCount: PythonBridgeJSON.intValue(item["count"]) ?? 0,
                ageDays: PythonBridgeJSON.intValue(item["age_days"]) ?? 0,
                expiresUnixSeconds: PythonBridgeJSON.int64Value(item["expires"]) ?? 0
            )
        }
    }

    static func decodeLoginCheck(_ dict: [String: Any]) -> LoginCheckResult {
        let stateRaw = (dict["state"] as? String) ?? "saved"
        let state = LoginCheckState(rawValue: stateRaw) ?? .saved
        return LoginCheckResult(
            state: state,
            text: (dict["text"] as? String) ?? "",
            offline: PythonBridgeJSON.boolValue(dict["offline"]) ?? false
        )
    }
}
