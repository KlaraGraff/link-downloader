import Foundation
#if canImport(Pan)
import Pan
#endif

/// Concrete `PanBinaryTransport` backed by gomobile's `Pan.xcframework` (`panmobile.Start`/`Send`/`Stop`).
///
/// When `Pan.xcframework` is directly importable by `PanKit`, `GomobilePanTransport()` binds directly
/// to `PanmobileStart` / `PanmobileSend` / `PanmobileStop`.
/// When `Pan.xcframework` is linked only at the host app target (per `ios/project.yml`), the host
/// can pass the three `Panmobile*` entry points via `GomobilePanTransport(start:send:stop:)`.
public final class GomobilePanTransport: PanBinaryTransport, @unchecked Sendable {
    public typealias StartHook = @Sendable (
        _ dataDir: String,
        _ downloadDir: String,
        _ appVersion: String,
        _ keyHex: String,
        _ onLine: @escaping @Sendable (String) -> Void
    ) throws -> Void
    public typealias SendHook = @Sendable (_ line: String) throws -> Void
    public typealias StopHook = @Sendable () -> Void

    private let startHook: StartHook
    private let sendHook: SendHook
    private let stopHook: StopHook

    #if canImport(Pan)
    private final class LineHandlerBridge: NSObject, PanmobileLineHandlerProtocol, @unchecked Sendable {
        let onLineHandler: @Sendable (String) -> Void

        init(onLineHandler: @escaping @Sendable (String) -> Void) {
            self.onLineHandler = onLineHandler
        }

        func onLine(_ line: String?) {
            guard let line else { return }
            onLineHandler(line)
        }
    }

    private final class BridgeRetention: @unchecked Sendable {
        private let lock = NSLock()
        private var bridge: LineHandlerBridge?

        func set(_ bridge: LineHandlerBridge?) {
            lock.lock()
            self.bridge = bridge
            lock.unlock()
        }
    }
    #endif

    public init() {
        #if canImport(Pan)
        let retention = BridgeRetention()
        self.startHook = { dataDir, downloadDir, appVersion, keyHex, onLine in
            let bridge = LineHandlerBridge(onLineHandler: onLine)
            retention.set(bridge)
            var err: NSError?
            let ok = PanmobileStart(dataDir, downloadDir, appVersion, keyHex, bridge, &err)
            if !ok {
                retention.set(nil)
                throw PanEngineError.startupFailed(err?.localizedDescription ?? "PanmobileStart failed")
            }
        }
        self.sendHook = { line in
            var err: NSError?
            let ok = PanmobileSend(line, &err)
            if !ok {
                throw PanEngineError.transportError(err?.localizedDescription ?? "PanmobileSend failed")
            }
        }
        self.stopHook = {
            PanmobileStop()
            retention.set(nil)
        }
        #else
        self.startHook = { _, _, _, _, _ in
            throw PanEngineError.startupFailed(
                "Pan.xcframework 未链接到 PanKit；请在宿主目标通过 GomobilePanTransport(start:send:stop:) 注入或在 Package.swift 挂载 Pan.xcframework"
            )
        }
        self.sendHook = { _ in
            throw PanEngineError.notRunning
        }
        self.stopHook = {}
        #endif
    }

    public init(
        start: @escaping StartHook,
        send: @escaping SendHook,
        stop: @escaping StopHook
    ) {
        self.startHook = start
        self.sendHook = send
        self.stopHook = stop
    }

    public func start(
        dataDir: String,
        downloadDir: String,
        appVersion: String,
        keyHex: String,
        onLine: @escaping @Sendable (String) -> Void
    ) throws {
        try startHook(dataDir, downloadDir, appVersion, keyHex, onLine)
    }

    public func send(line: String) throws {
        try sendHook(line)
    }

    public func stop() {
        stopHook()
    }
}
