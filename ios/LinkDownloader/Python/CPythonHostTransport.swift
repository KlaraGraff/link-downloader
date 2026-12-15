import CoreKit
import Darwin
import Foundation

private final class CPythonHostHandlerBox: @unchecked Sendable {
    static let shared = CPythonHostHandlerBox()

    private let lock = NSLock()
    private var handler: (@Sendable (_ kind: String, _ payloadJSON: String) -> String)?

    func set(_ newHandler: @escaping @Sendable (_ kind: String, _ payloadJSON: String) -> String) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    func invoke(kind: String, payloadJSON: String) -> String {
        lock.lock()
        let current = handler
        lock.unlock()
        guard let current else {
            return "{\"ok\":false,\"error\":\"Swift host handler not registered\"}"
        }
        return current(kind, payloadJSON)
    }
}

private func cpythonHostCallbackTrampoline(
    _ kindPtr: UnsafePointer<CChar>?,
    _ payloadPtr: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    let kind = kindPtr.map { String(cString: $0) } ?? ""
    let payload = payloadPtr.map { String(cString: $0) } ?? "{}"
    let response = CPythonHostHandlerBox.shared.invoke(kind: kind, payloadJSON: payload)
    return strdup(response)
}

/// Concrete `PyHostTransport` backed by `PyHost.c` and BeeWare `Python.xcframework`.
/// Kept in the App target so `CoreKit` stays free of direct CPython binary framework dependencies.
public final class CPythonHostTransport: PyHostTransport, @unchecked Sendable {
    public init() {}

    /// Resolves `<bundle>/python` where `sync_python.sh` and BeeWare `install_python` place Python assets.
    public static func defaultPythonHome(bundle: Bundle = .main) -> String {
        let root = bundle.resourceURL ?? bundle.bundleURL
        return root.appendingPathComponent("python", isDirectory: true).path
    }

    public func start(pythonHome: String, appSupport: String, caches: String) throws {
        var errorPtr: UnsafeMutablePointer<CChar>?
        let code = pythonHome.withCString { homeC in
            appSupport.withCString { supportC in
                caches.withCString { cachesC in
                    pyhost_start(homeC, supportC, cachesC, &errorPtr)
                }
            }
        }
        defer {
            if let errorPtr {
                pyhost_free(errorPtr)
            }
        }
        guard code == 0 else {
            let message = errorPtr.map { String(cString: $0) } ?? "pyhost_start returned \(code)"
            throw PythonBridgeError.startupFailed(message)
        }
    }

    public func call(function: String, argsJSON: String) throws -> String {
        let rawPtr: UnsafeMutablePointer<CChar>? = function.withCString { fnC in
            argsJSON.withCString { argsC in
                pyhost_call(fnC, argsC)
            }
        }
        guard let rawPtr else {
            throw PythonBridgeError.remoteError(code: "null_response", message: "pyhost_call returned NULL")
        }
        defer { pyhost_free(rawPtr) }
        return String(cString: rawPtr)
    }

    public func setHostHandler(_ handler: @escaping @Sendable (_ kind: String, _ payloadJSON: String) -> String) {
        CPythonHostHandlerBox.shared.set(handler)
        pyhost_set_host(cpythonHostCallbackTrampoline)
    }
}
