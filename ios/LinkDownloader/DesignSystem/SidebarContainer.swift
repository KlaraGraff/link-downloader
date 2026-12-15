import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Thin Claude-aligned interactive sidebar drawer for compact iOS width (PLAN.md §2 / §10).
/// On regular width (iPad), the app uses native `NavigationSplitView` directly.
struct SidebarContainer<Sidebar: View, Content: View>: View {
    @Binding var isOpen: Bool
    let edgeDragEnabled: Bool
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let content: () -> Content

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var dragTranslation: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let drawerWidth = min(proxy.size.width * 0.86, 360)
            let openProgress = computedProgress(drawerWidth: drawerWidth)

            ZStack(alignment: .leading) {
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .offset(x: reduceMotion ? 0 : openProgress * drawerWidth * 0.24)
                    .allowsHitTesting(!isOpen)

                if openProgress > 0.001 {
                    palette.scrim
                        .opacity(openProgress)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                                isOpen = false
                            }
                        }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel("关闭侧边栏")
                }

                if reduceMotion {
                    if isOpen {
                        sidebar()
                            .frame(width: drawerWidth)
                            .frame(maxHeight: .infinity)
                            .background(palette.sidebar.ignoresSafeArea())
                            .transition(.opacity)
                    }
                } else {
                    sidebar()
                        .environment(\.isSparkAnimationPaused, !isOpen && openProgress <= 0.001)
                        .frame(width: drawerWidth)
                        .frame(maxHeight: .infinity)
                        .background(palette.sidebar.ignoresSafeArea())
                        .shadow(color: .black.opacity(0.16 * openProgress), radius: 22, x: 6, y: 0)
                        .offset(x: -drawerWidth + openProgress * drawerWidth)
                        .allowsHitTesting(isOpen)
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 16, coordinateSpace: .local)
                    .updating($dragTranslation) { value, state, _ in
                        guard shouldTrackDrag(startX: value.startLocation.x, translation: value.translation) else { return }
                        state = value.translation.width
                    }
                    .onEnded { value in
                        guard shouldTrackDrag(startX: value.startLocation.x, translation: value.translation) else { return }
                        let velocityX = value.velocity.width
                        let predicted = value.predictedEndTranslation.width
                        let shouldOpen: Bool
                        if isOpen {
                            shouldOpen = velocityX > -320 && predicted > -drawerWidth * 0.32
                        } else {
                            shouldOpen = velocityX > 320 || predicted > drawerWidth * 0.30
                        }
                        if shouldOpen {
                            dismissKeyboard()
                        }
                        let currentProgress = computedProgress(drawerWidth: drawerWidth)
                        let targetProgress: CGFloat = shouldOpen ? 1 : 0
                        let remainingDistance = max(abs(targetProgress - currentProgress) * drawerWidth, 24)
                        let normalizedVelocity = min(max(abs(velocityX) / remainingDistance, 0), 8)
                        let finishAnimation: Animation = normalizedVelocity > 0.5
                            ? .interpolatingSpring(
                                duration: Motion.drawerResponse,
                                bounce: 0,
                                initialVelocity: normalizedVelocity
                            )
                            : Motion.drawerSpring
                        withAnimation(Motion.resolve(finishAnimation, reduceMotion: reduceMotion)) {
                            isOpen = shouldOpen
                        }
                    }
            )
            .onChange(of: isOpen) { _, opened in
                if opened {
                    dismissKeyboard()
                }
            }
            .onChange(of: dragTranslation > 2) { _, isDraggingOpen in
                if isDraggingOpen && !isOpen {
                    dismissKeyboard()
                }
            }
            .sensoryFeedback(Motion.Feedback.drawerToggle, trigger: isOpen)
        }
    }

    private func dismissKeyboard() {
        #if canImport(UIKit)
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        #endif
    }

    private func shouldTrackDrag(startX: CGFloat, translation: CGSize) -> Bool {
        let isHorizontal = abs(translation.width) > abs(translation.height) * 1.2
        guard isHorizontal else { return false }
        if isOpen {
            return translation.width < 0
        }
        return edgeDragEnabled && startX < 36 && translation.width > 0
    }

    private func computedProgress(drawerWidth: CGFloat) -> CGFloat {
        guard drawerWidth > 0 else { return 0 }
        let base: CGFloat = isOpen ? 1 : 0
        let delta = dragTranslation / drawerWidth
        return max(0, min(1, base + delta))
    }
}
