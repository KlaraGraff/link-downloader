import SwiftUI

/// Centralized animation & haptic constants aligned to the Claude iOS app (PLAN.md §2).
/// When the system "Reduce Motion" setting is enabled, spring motions fall back to gentle fades.
enum Motion {
    // MARK: - Spring Parameters (Claude iOS reference tuning)

    /// Interactive slide-out sidebar drawer snap / open / close.
    static let drawerResponse: Double = 0.36
    static let drawerDamping: Double = 0.90
    static let drawerSpring: Animation = .spring(response: drawerResponse, dampingFraction: drawerDamping)

    /// Result card entrance and list insertions.
    static let cardAppearResponse: Double = 0.40
    static let cardAppearDamping: Double = 0.86
    static let cardAppear: Animation = .spring(response: cardAppearResponse, dampingFraction: cardAppearDamping)

    /// Bottom link composer growth, action button swap (paste <-> submit), and keyboard dock transition.
    static let composerResponse: Double = 0.28
    static let composerDamping: Double = 0.88
    static let composerExpand: Animation = .spring(response: composerResponse, dampingFraction: composerDamping)

    /// Sheet / modal detent and content transitions.
    static let sheetResponse: Double = 0.38
    static let sheetDamping: Double = 0.92
    static let sheetTransition: Animation = .spring(response: sheetResponse, dampingFraction: sheetDamping)

    /// Tactile button press and release.
    static let buttonPressResponse: Double = 0.22
    static let buttonPressDamping: Double = 0.80
    static let buttonPress: Animation = .spring(response: buttonPressResponse, dampingFraction: buttonPressDamping)
    static let buttonPressedScale: CGFloat = 0.96

    /// Toast banner entrance / exit.
    static let toastDuration: Double = 0.24
    static let toastSpring: Animation = .spring(response: 0.30, dampingFraction: 0.88)

    /// Crisp numeric text updates (percentages, speeds, counters).
    static let numericTransition: Animation = .snappy(duration: 0.22)

    /// Smooth linear progress bar interpolation between 4 Hz samples.
    static let progressBar: Animation = .spring(duration: 0.28, bounce: 0)

    /// Fallback fade when Accessibility -> Reduce Motion is enabled.
    static let reducedMotionDuration: Double = 0.18
    static let reducedMotionFallback: Animation = .easeInOut(duration: reducedMotionDuration)

    /// Resolves the requested animation while honoring Reduce Motion.
    static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedMotionFallback : animation
    }

    // MARK: - Sensory Feedback Tokens

    enum Feedback {
        static let drawerToggle: SensoryFeedback = .impact(weight: .light, intensity: 0.7)
        static let buttonTap: SensoryFeedback = .impact(flexibility: .soft, intensity: 0.65)
        static let selection: SensoryFeedback = .selection
        static let pasteSuccess: SensoryFeedback = .selection
        static let submitLink: SensoryFeedback = .impact(weight: .medium, intensity: 0.8)
        static let success: SensoryFeedback = .success
        static let warning: SensoryFeedback = .warning
    }
}

/// Subtle tactile press style matching Claude iOS action buttons.
struct ClaudePressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? Motion.buttonPressedScale : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(Motion.resolve(Motion.buttonPress, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}
