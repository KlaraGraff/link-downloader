import CoreGraphics
import Foundation
// One line per on-screen window: owner|pid|layer|width x height
for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [] {
    let b = w["kCGWindowBounds"] as? [String: Any] ?? [:]
    print("\(w["kCGWindowOwnerName"] ?? "?")|\(w["kCGWindowOwnerPID"] ?? 0)|\(w["kCGWindowLayer"] ?? 0)|\(b["Width"] ?? 0)x\(b["Height"] ?? 0)")
}
