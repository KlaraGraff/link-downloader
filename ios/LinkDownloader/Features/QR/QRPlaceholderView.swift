import SwiftUI

/// Placeholder sheet for native `DataScannerViewController` + Vision QR scanner (wired in M11).
struct QRPlaceholderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("扫二维码 / 识别图片", systemImage: "qrcode.viewfinder")
            } description: {
                Text("将使用苹果原生 DataScannerViewController 与 Vision 识别视频或网盘分享二维码（M11 里程碑接入）。")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("扫码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
