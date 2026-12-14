import SwiftUI

/// Placeholder sheet for website / Bilibili login & cookie import (wired in M8).
struct LoginPlaceholderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("网站登录信息", systemImage: "globe")
            } description: {
                Text("B站扫码 / 短信登录、WKWebView 网页登录与 cookies.txt 导入将在 M8 里程碑接入，本地密钥使用钥匙串 AES-256-GCM 加密。")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("网站登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
