import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Pure gesture arbitration and motion math for `SidebarContainer` (N5/N6/N7/N8).
enum SidebarGesturePolicy {
    /// Strict leading screen-edge zone (≤ 20 pt) so horizontal `ScrollView`s and list swipe actions are untouched.
    static let edgeWidth: CGFloat = 20
    /// Minimum horizontal-to-vertical travel ratio required to lock a gesture into drawer tracking.
    static let horizontalLockRatio: CGFloat = 1.5
    /// Signed velocity threshold (pt/s) that commits an open/close flick.
    static let commitVelocity: CGFloat = 320
    /// Opposing signed velocity threshold (pt/s) that cancels a reversed drag.
    static let reversalVelocity: CGFloat = 120
    /// Fractional predicted translation required to open a closed drawer.
    static let openProgressThreshold: CGFloat = 0.30
    /// Fractional predicted translation required to close an open drawer.
    static let closeProgressThreshold: CGFloat = 0.32

    static func directionSign(for layoutDirection: LayoutDirection) -> CGFloat {
        layoutDirection == .rightToLeft ? -1 : 1
    }

    static func isInLeadingEdge(
        startX: CGFloat,
        containerWidth: CGFloat,
        layoutDirection: LayoutDirection
    ) -> Bool {
        guard containerWidth > 0 else { return false }
        switch layoutDirection {
        case .leftToRight:
            return startX >= 0 && startX <= edgeWidth
        case .rightToLeft:
            return startX >= containerWidth - edgeWidth && startX <= containerWidth
        @unknown default:
            return startX >= 0 && startX <= edgeWidth
        }
    }

    static func shouldLockToTracking(
        isOpen: Bool,
        edgeDragEnabled: Bool,
        startX: CGFloat,
        translation: CGSize,
        containerWidth: CGFloat,
        layoutDirection: LayoutDirection
    ) -> Bool {
        let absX = abs(translation.width)
        let absY = abs(translation.height)
        guard absX > absY * horizontalLockRatio else { return false }

        let signedDx = translation.width * directionSign(for: layoutDirection)
        if isOpen {
            return signedDx < 0
        }
        guard edgeDragEnabled else { return false }
        guard isInLeadingEdge(
            startX: startX,
            containerWidth: containerWidth,
            layoutDirection: layoutDirection
        ) else {
            return false
        }
        return signedDx > 0
    }

    static func progress(
        isOpen: Bool,
        signedDragOffset: CGFloat,
        drawerWidth: CGFloat
    ) -> CGFloat {
        guard drawerWidth > 0 else { return isOpen ? 1 : 0 }
        let base: CGFloat = isOpen ? 1 : 0
        let delta = signedDragOffset / drawerWidth
        return max(0, min(1, base + delta))
    }

    static func shouldOpenOnRelease(
        isOpen: Bool,
        signedTranslation: CGFloat,
        signedVelocity: CGFloat,
        signedPredicted: CGFloat,
        drawerWidth: CGFloat
    ) -> Bool {
        guard drawerWidth > 0 else { return isOpen }
        if isOpen {
            if signedTranslation >= 0 || signedVelocity > reversalVelocity {
                return true
            }
            return signedVelocity > -commitVelocity && signedPredicted > -drawerWidth * closeProgressThreshold
        } else {
            if signedTranslation <= 0 || signedVelocity < -reversalVelocity {
                return false
            }
            return signedVelocity > commitVelocity || signedPredicted > drawerWidth * openProgressThreshold
        }
    }

    static func finishAnimation(
        currentProgress: CGFloat,
        targetOpen: Bool,
        signedVelocity: CGFloat,
        drawerWidth: CGFloat,
        reduceMotion: Bool
    ) -> Animation {
        if reduceMotion {
            return Motion.resolve(Motion.drawerSpring, reduceMotion: true)
        }
        let targetProgress: CGFloat = targetOpen ? 1 : 0
        let remainingDistance = max(abs(targetProgress - currentProgress) * drawerWidth, 24)
        let velocityTowardTarget = targetOpen ? signedVelocity : -signedVelocity
        guard velocityTowardTarget > 0 else {
            return Motion.drawerSpring
        }
        let normalizedVelocity = min(velocityTowardTarget / remainingDistance, 8)
        guard normalizedVelocity > 0.5 else {
            return Motion.drawerSpring
        }
        return .interpolatingSpring(
            duration: Motion.drawerResponse,
            bounce: 0,
            initialVelocity: normalizedVelocity
        )
    }
}

enum SidebarDragPhase: Equatable {
    case idle
    case tracking
    case rejected
}

struct SidebarDragResolution: Equatable {
    let shouldOpen: Bool
    let shouldAnimate: Bool
    let signedVelocity: CGFloat
    let usesReducedMotionFade: Bool
}

/// Per-gesture direction-lock state for `SidebarContainer`.
/// Once locked to `.tracking`, reversals and diagonals continue tracking smoothly and always
/// finish with an animated spring (or Reduce Motion fade) instead of snapping back.
struct SidebarDragSession: Equatable {
    private(set) var phase: SidebarDragPhase = .idle
    private(set) var signedOffset: CGFloat = 0

    var isTracking: Bool { phase == .tracking }
    var needsAnimatedReset: Bool { phase == .tracking || abs(signedOffset) > 0.001 }

    mutating func update(
        isOpen: Bool,
        edgeDragEnabled: Bool,
        startX: CGFloat,
        translation: CGSize,
        containerWidth: CGFloat,
        layoutDirection: LayoutDirection
    ) {
        switch phase {
        case .rejected:
            return
        case .idle:
            if SidebarGesturePolicy.shouldLockToTracking(
                isOpen: isOpen,
                edgeDragEnabled: edgeDragEnabled,
                startX: startX,
                translation: translation,
                containerWidth: containerWidth,
                layoutDirection: layoutDirection
            ) {
                phase = .tracking
                signedOffset = translation.width * SidebarGesturePolicy.directionSign(for: layoutDirection)
            } else {
                phase = .rejected
                signedOffset = 0
            }
        case .tracking:
            signedOffset = translation.width * SidebarGesturePolicy.directionSign(for: layoutDirection)
        }
    }

    func resolveEnd(
        isOpen: Bool,
        translation: CGSize,
        velocity: CGSize,
        predictedEndTranslation: CGSize,
        drawerWidth: CGFloat,
        layoutDirection: LayoutDirection,
        reduceMotion: Bool
    ) -> SidebarDragResolution? {
        guard phase == .tracking else { return nil }

        let sign = SidebarGesturePolicy.directionSign(for: layoutDirection)
        let signedTranslation = translation.width * sign
        let signedVelocity = velocity.width * sign
        let signedPredicted = predictedEndTranslation.width * sign

        let shouldOpen = SidebarGesturePolicy.shouldOpenOnRelease(
            isOpen: isOpen,
            signedTranslation: signedTranslation,
            signedVelocity: signedVelocity,
            signedPredicted: signedPredicted,
            drawerWidth: drawerWidth
        )
        return SidebarDragResolution(
            shouldOpen: shouldOpen,
            shouldAnimate: true,
            signedVelocity: signedVelocity,
            usesReducedMotionFade: reduceMotion
        )
    }

    mutating func reset() {
        phase = .idle
        signedOffset = 0
    }
}

/// Thin Claude-aligned interactive sidebar drawer for compact iOS width (PLAN.md §2 / §10).
/// On regular width (iPad), the app uses native `NavigationSplitView` directly.
struct SidebarContainer<Sidebar: View, Content: View>: View {
    @Binding var isOpen: Bool
    let edgeDragEnabled: Bool
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let content: () -> Content

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection

    @GestureState private var isGestureActive: Bool = false
    @State private var dragSession = SidebarDragSession()
    @State private var isOverlaySettling: Bool = false

    var body: some View {
        GeometryReader { proxy in
            let containerWidth = proxy.size.width
            let drawerWidth = min(containerWidth * 0.86, 360)
            let openProgress = SidebarGesturePolicy.progress(
                isOpen: isOpen,
                signedDragOffset: dragSession.signedOffset,
                drawerWidth: drawerWidth
            )
            let shadowOffsetX: CGFloat = layoutDirection == .rightToLeft ? -6 : 6
            let gestureMask: GestureMask = (isOpen || edgeDragEnabled) ? .all : .subviews
            let showDrawerOverlay = isOpen || dragSession.needsAnimatedReset || isOverlaySettling

            ZStack(alignment: .leading) {
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .offset(x: reduceMotion ? 0 : openProgress * drawerWidth * 0.24)
                    .allowsHitTesting(!isOpen)
                    .accessibilityHidden(isOpen)

                if showDrawerOverlay {
                    ZStack(alignment: .leading) {
                        palette.scrim
                            .opacity(openProgress)
                            .ignoresSafeArea()
                            .allowsHitTesting(isOpen)
                            .onTapGesture {
                                closeDrawerAnimated(animation: Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion))
                            }
                            .accessibilityAddTraits(.isButton)
                            .accessibilityLabel("关闭侧边栏")
                            .accessibilityHidden(!isOpen)

                        sidebar()
                            .environment(\.isSparkAnimationPaused, !isOpen && openProgress <= 0.001)
                            .frame(width: drawerWidth)
                            .frame(maxHeight: .infinity)
                            .background(palette.sidebar.ignoresSafeArea())
                            .shadow(color: .black.opacity(0.16 * openProgress), radius: 22, x: shadowOffsetX, y: 0)
                            .offset(x: reduceMotion ? 0 : -drawerWidth + openProgress * drawerWidth)
                            .opacity(reduceMotion ? openProgress : 1)
                            .allowsHitTesting(isOpen)
                            .accessibilityHidden(!isOpen)
                            .transition(reduceMotion ? .opacity : .move(edge: .leading))
                    }
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 12, coordinateSpace: .local)
                    .updating($isGestureActive) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        dragSession.update(
                            isOpen: isOpen,
                            edgeDragEnabled: edgeDragEnabled,
                            startX: value.startLocation.x,
                            translation: value.translation,
                            containerWidth: containerWidth,
                            layoutDirection: layoutDirection
                        )
                    }
                    .onEnded { value in
                        let currentProgress = SidebarGesturePolicy.progress(
                            isOpen: isOpen,
                            signedDragOffset: dragSession.signedOffset,
                            drawerWidth: drawerWidth
                        )
                        guard let resolution = dragSession.resolveEnd(
                            isOpen: isOpen,
                            translation: value.translation,
                            velocity: value.velocity,
                            predictedEndTranslation: value.predictedEndTranslation,
                            drawerWidth: drawerWidth,
                            layoutDirection: layoutDirection,
                            reduceMotion: reduceMotion
                        ) else {
                            dragSession.reset()
                            return
                        }
                        if resolution.shouldOpen {
                            dismissKeyboard()
                        }
                        let animation = SidebarGesturePolicy.finishAnimation(
                            currentProgress: currentProgress,
                            targetOpen: resolution.shouldOpen,
                            signedVelocity: resolution.signedVelocity,
                            drawerWidth: drawerWidth,
                            reduceMotion: reduceMotion
                        )
                        if resolution.shouldOpen {
                            isOverlaySettling = false
                            withAnimation(animation) {
                                isOpen = true
                                dragSession.reset()
                            }
                        } else {
                            closeDrawerAnimated(animation: animation)
                        }
                    },
                including: gestureMask
            )
            .onChange(of: isGestureActive) { _, active in
                if !active && dragSession.needsAnimatedReset {
                    let animation = Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)
                    if isOpen {
                        withAnimation(animation) {
                            dragSession.reset()
                        }
                    } else {
                        closeDrawerAnimated(animation: animation)
                    }
                } else if !active && dragSession.phase != .idle {
                    dragSession.reset()
                }
            }
            .onChange(of: edgeDragEnabled) { _, enabled in
                if !enabled && !isOpen && dragSession.needsAnimatedReset {
                    closeDrawerAnimated(animation: Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion))
                }
            }
            .onChange(of: isOpen) { _, opened in
                if opened {
                    isOverlaySettling = false
                    dismissKeyboard()
                }
            }
            .onChange(of: dragSession.isTracking && dragSession.signedOffset > 2) { _, isDraggingOpen in
                if isDraggingOpen && !isOpen {
                    dismissKeyboard()
                }
            }
            .sensoryFeedback(Motion.Feedback.drawerToggle, trigger: isOpen)
        }
    }

    private func closeDrawerAnimated(animation: Animation) {
        isOverlaySettling = true
        withAnimation(animation) {
            isOpen = false
            dragSession.reset()
        } completion: {
            if !isOpen && !dragSession.needsAnimatedReset {
                isOverlaySettling = false
            }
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
}
