import SwiftUI

/// Thin floating toast pill overlay (the second of the two light custom elements in PLAN.md §2).
struct ToastOverlay: View {
    let message: String?
    var bottomPadding: CGFloat = 28

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack {
            Spacer()
            if let message, !message.isEmpty {
                Text(message)
                    .id(message)
                    .font(AppTypography.sans(size: 14, weight: .medium, relativeTo: .subheadline))
                    .foregroundStyle(palette.text)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .stroke(palette.border, lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(palette.isDark ? 0.28 : 0.10), radius: 12, y: 4)
                    .padding(.horizontal, 20)
                    .padding(.bottom, bottomPadding)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.resolve(Motion.toastSpring, reduceMotion: reduceMotion), value: message)
        .allowsHitTesting(false)
    }
}
