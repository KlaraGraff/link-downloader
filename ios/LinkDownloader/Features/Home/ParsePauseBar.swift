import CoreKit
import SwiftUI

/// Under the results title: the switch to pause or continue all.
struct ParsePauseBar: View {
    let viewModel: HomeViewModel

    @Environment(\.palette) private var palette
    /// A batch that is done within half a second does not flash the switch.
    @State private var showsSwitch = false

    var body: some View {
        let queued = viewModel.queuedCount
        let active = viewModel.pausableCount
        let paused = viewModel.pausedCount
        VStack(spacing: 8) {
            if showsSwitch, active > 1 || paused > 0 {
                let pauses = queued > 0 || paused == 0
                row(pauses
                    ? (queued > 0 ? "排队中 \(queued) 个" + (paused > 0 ? " · 已暂停 \(paused) 个" : "") : "可暂停 \(active) 个")
                    : "已暂停 \(paused) 个") {
                    if pauses {
                        Button { viewModel.pauseParsing() } label: { Label("暂停解析", systemImage: "pause") }
                    } else {
                        Button { Task { await viewModel.resumeParsing() } } label: { Label("继续解析", systemImage: "play") }
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .controlSize(.small)
        .task(id: "\(active > 1) \(paused > 0)") {
            if active > 1, paused == 0, !showsSwitch { try? await Task.sleep(for: .milliseconds(500)) }
            if !Task.isCancelled { showsSwitch = active > 1 || paused > 0 }
        }
    }

    private func row(_ text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 10) {
            Text(text)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(palette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            button()
        }
        .padding(.horizontal, 4)
    }
}
