import SwiftUI

/// Compatibility wrapper preserving `PanPlaceholderView` symbol for `RootView.swift` (Wave 1 isolation; WO-08 cleans up name).
struct PanPlaceholderView: View {
    let showsMenuButton: Bool

    var body: some View {
        PanView(showsMenuButton: showsMenuButton)
    }
}
