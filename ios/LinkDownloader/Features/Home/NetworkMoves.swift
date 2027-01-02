import Foundation
import Network

enum NetworkMoves {
    /// One value each time another network takes over.
    static func stream() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            nonisolated(unsafe) var route = NetworkRoute() // only used on the monitor's serial queue
            monitor.pathUpdateHandler = { path in
                let all = path.availableInterfaces
                // Under a VPN (`other`) the network below it counts too.
                let used = [all.first, all.first { $0.type != .other }].compactMap { $0?.name }
                if route.moved(to: path.status == .satisfied ? "\(used) \(path.gateways)" : nil) { continuation.yield() }
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "io.github.klaragraff.linkdownloader.network-moves"))
        }
    }
}
