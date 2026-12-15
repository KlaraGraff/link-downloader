import SwiftUI

/// Compatibility wrapper preserving `TelegramPlaceholderView` symbol for `RootView.swift` (Wave 1 isolation; WO-08 cleans up name).
struct TelegramPlaceholderView: View {
    let showsMenuButton: Bool

    var body: some View {
        TelegramView(showsMenuButton: showsMenuButton)
    }
}
