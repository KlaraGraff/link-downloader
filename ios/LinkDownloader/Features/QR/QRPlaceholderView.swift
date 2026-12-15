import SwiftUI

/// Thin forwarding wrapper preserving `QRPlaceholderView` for `RootView.swift` (WO-07).
struct QRPlaceholderView: View {
    var body: some View {
        QRScannerView()
    }
}
