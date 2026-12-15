import SwiftUI

/// Thin forwarding wrapper preserving `LoginPlaceholderView` for `RootView.swift` (WO-07).
struct LoginPlaceholderView: View {
    var body: some View {
        LoginView()
    }
}
