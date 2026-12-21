import CoreGraphics
import Foundation

public extension DanmakuLayout {
    func visibleIndices(at time: Double, ahead: Double = 0) -> [Int] {
        func upperBound(_ limit: Double) -> Int {
            var low = 0, high = items.count
            while low < high {
                let mid = (low + high) / 2
                if items[mid].startTime <= limit { low = mid + 1 } else { high = mid }
            }
            return low
        }
        let first = upperBound(time - max(scrollSeconds, fixedSeconds))
        return (first..<upperBound(time + ahead)).filter { items[$0].endTime(in: self) > time }
    }
}

public struct LiveSprite: Sendable {
    public let image: CGImage
    public let start, end: CGPoint

    public func origin(at time: Double, item: DanmakuItem, layout: DanmakuLayout) -> CGPoint {
        let progress = (time - item.startTime) / item.duration(in: layout)
        return CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y)
    }
}

public actor DanmakuTimeline {
    public nonisolated let layout: DanmakuLayout
    private let renderer: DanmakuSpriteRenderer
    private var cache: [Int: LiveSprite] = [:]

    /// Parses and lays out XML synchronously. Construct the timeline off the main thread.
    public init(data: Data, pixels: CGSize, options: DanmakuOptions) throws {
        layout = try DanmakuLayoutParser.parseXML(
            data: data, videoWidth: Int(pixels.width), videoHeight: Int(pixels.height),
            displayAreaPercent: options.area, fontScale: options.size, samplingStride: options.stride,
            minimumWeight: options.blockLevel, opacity: 1)
        renderer = DanmakuSpriteRenderer(layout: layout, renderSize: pixels)
    }

    public func sprites(at time: Double) -> [Int: LiveSprite] {
        dispatchPrecondition(condition: .notOnQueue(.main))
        var next: [Int: LiveSprite] = [:]
        for index in layout.visibleIndices(at: time, ahead: 1) {
            if Task.isCancelled { return [:] }
            if let sprite = cache[index] {
                next[index] = sprite
            } else {
                let item = layout.items[index]
                guard let image = renderer.image(for: item) else { continue }
                next[index] = LiveSprite(image: image,
                    start: renderer.origin(for: item, progress: 0, sprite: image),
                    end: renderer.origin(for: item, progress: 1, sprite: image))
            }
        }
        cache = next
        return next
    }
}
