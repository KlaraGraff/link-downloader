import SwiftUI

private struct SparkAnimationPausedKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var isSparkAnimationPaused: Bool {
        get { self[SparkAnimationPausedKey.self] }
        set { self[SparkAnimationPausedKey.self] = newValue }
    }
}

/// Brand Spark + download arrow mark ported directly from Android `Ui.kt` (`drawSpark`).
struct SparkMark: View {
    var size: CGFloat = 46
    var busy: Bool = false
    var paused: Bool = false
    var color: Color?

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSparkAnimationPaused) private var envPaused

    private static let rays: [CGFloat] = [0.300, 0.214, 0.270, 0.206, 0.188, 0.0, 0.180, 0.274, 0.202, 0.288]

    var body: some View {
        let tint = color ?? palette.brand
        let isPaused = paused || envPaused
        if busy && !reduceMotion && !isPaused {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isPaused)) { context in
                let elapsed: Double? = context.cadence == .live ? context.date.timeIntervalSinceReferenceDate : nil
                Canvas { graphics, canvasSize in
                    drawSpark(in: &graphics, size: canvasSize, color: tint, elapsed: elapsed)
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        } else {
            Canvas { graphics, canvasSize in
                drawSpark(in: &graphics, size: canvasSize, color: tint, elapsed: nil)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
    }

    private func drawSpark(in context: inout GraphicsContext, size: CGSize, color: Color, elapsed: Double?) {
        let side = min(size.width, size.height)
        let unit = side / 0.80
        let originX = size.width / 2 - 0.5 * unit
        let originY = size.height / 2 - 0.44 * unit

        var ctx = context
        ctx.translateBy(x: originX, y: originY)

        let cx = 0.5 * unit
        let cy = 0.415 * unit
        let period = 1.3

        for (index, lengthRatio) in Self.rays.enumerated() where lengthRatio > 0 {
            let scale: CGFloat
            if let t = elapsed {
                scale = 1.0 + 0.17 * CGFloat(sin(t * 2.0 * .pi / period - Double(index) * 0.85))
            } else {
                scale = 1.0
            }

            var rayCtx = ctx
            rayCtx.translateBy(x: cx, y: cy)
            rayCtx.rotate(by: .degrees(-90.0 + 36.0 * Double(index)))
            rayCtx.translateBy(x: -cx, y: -cy)

            let rayPath = makeRayPath(
                cx: cx,
                cy: cy,
                length: lengthRatio * unit * scale,
                baseWidth: 0.092 * unit,
                tipWidth: 0.068 * unit
            )
            rayCtx.fill(rayPath, with: .color(color))
        }

        let hubRadius = 0.094 * unit
        let hubRect = CGRect(x: cx - hubRadius, y: cy - hubRadius, width: hubRadius * 2, height: hubRadius * 2)
        ctx.fill(Path(ellipseIn: hubRect), with: .color(color))

        let dy: CGFloat
        if let t = elapsed {
            dy = 0.03 * unit * CGFloat(0.5 - 0.5 * cos(t * 2.0 * .pi / period))
        } else {
            dy = 0
        }

        let stemWidth = 0.080 * unit
        let stemRect = CGRect(x: cx - stemWidth / 2, y: cy, width: stemWidth, height: 0.242 * unit + dy)
        ctx.fill(Path(roundedRect: stemRect, cornerRadius: stemWidth / 2), with: .color(color))

        let headY = cy + 0.222 * unit + dy
        let headX = 0.112 * unit
        let triPoints = [
            CGPoint(x: cx - headX, y: headY),
            CGPoint(x: cx + headX, y: headY),
            CGPoint(x: cx, y: cy + 0.342 * unit + dy)
        ]
        ctx.fill(makeRoundedTriangle(points: triPoints, radius: 0.026 * unit), with: .color(color))
    }

    private func makeRayPath(cx: CGFloat, cy: CGFloat, length: CGFloat, baseWidth: CGFloat, tipWidth: CGFloat) -> Path {
        let radius = tipWidth / 2
        let tipX = max(length - radius, radius)
        var path = Path()
        path.move(to: CGPoint(x: cx, y: cy - baseWidth / 2))
        path.addLine(to: CGPoint(x: cx + tipX, y: cy - radius))
        path.addArc(
            center: CGPoint(x: cx + tipX, y: cy),
            radius: radius,
            startAngle: .degrees(-90),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: cx, y: cy + baseWidth / 2))
        path.closeSubpath()
        return path
    }

    private func makeRoundedTriangle(points: [CGPoint], radius: CGFloat) -> Path {
        var path = Path()
        for idx in points.indices {
            let cur = points[idx]
            let prev = points[(idx + points.count - 1) % points.count]
            let next = points[(idx + 1) % points.count]

            let v1 = normalize(CGPoint(x: prev.x - cur.x, y: prev.y - cur.y))
            let v2 = normalize(CGPoint(x: next.x - cur.x, y: next.y - cur.y))
            let dot = max(-1.0, min(1.0, v1.x * v2.x + v1.y * v2.y))
            let angle = acos(dot)
            let dist = radius / tan(angle / 2)

            let start = CGPoint(x: cur.x + v1.x * dist, y: cur.y + v1.y * dist)
            let end = CGPoint(x: cur.x + v2.x * dist, y: cur.y + v2.y * dist)
            if idx == 0 {
                path.move(to: start)
            } else {
                path.addLine(to: start)
            }
            path.addQuadCurve(to: end, control: cur)
        }
        path.closeSubpath()
        return path
    }

    private func normalize(_ pt: CGPoint) -> CGPoint {
        let len = max(hypot(pt.x, pt.y), 0.0001)
        return CGPoint(x: pt.x / len, y: pt.y / len)
    }
}
