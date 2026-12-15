import SwiftUI

/// Native metered-network confirmation dialog modifier (PLAN.md §8 / WO-05).
struct MeteredAlertModifier: ViewModifier {
    @Binding var isPresented: Bool
    let pausedCount: Int
    let remainingBytes: Int64
    let onAllowCellular: () -> Void
    let onWaitForWiFi: () -> Void

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "正在使用移动数据",
                isPresented: $isPresented,
                titleVisibility: .visible
            ) {
                Button("继续用流量下载") {
                    onAllowCellular()
                }
                Button("等连上 Wi-Fi", role: .cancel) {
                    onWaitForWiFi()
                }
            } message: {
                Text(dialogMessage)
            }
    }

    private var dialogMessage: String {
        let countPart = pausedCount > 0 ? "已暂停 \(pausedCount) 个任务" : "下载已暂停"
        let sizePart = remainingBytes > 0 ? "（剩余约 \(HomeFormatting.bytes(remainingBytes))）" : ""
        return "为避免消耗移动流量，\(countPart)\(sizePart)。连上 Wi-Fi 后会自动继续；也可以在「设置 → 后台与网络」中修改默认策略。"
    }
}

extension View {
    func meteredNetworkAlert(
        isPresented: Binding<Bool>,
        pausedCount: Int,
        remainingBytes: Int64,
        onAllowCellular: @escaping () -> Void,
        onWaitForWiFi: @escaping () -> Void
    ) -> some View {
        modifier(
            MeteredAlertModifier(
                isPresented: isPresented,
                pausedCount: pausedCount,
                remainingBytes: remainingBytes,
                onAllowCellular: onAllowCellular,
                onWaitForWiFi: onWaitForWiFi
            )
        )
    }
}
