import CoreKit
import SwiftUI

/// Under the results title: why a site's links wait, and the switch to pause or continue all.
struct ParsePauseBar: View {
    let viewModel: HomeViewModel

    @Environment(\.palette) private var palette
    /// A batch that is done within half a second does not flash the switch.
    @State private var showsSwitch = false

    var body: some View {
        let queued = viewModel.queuedCount
        let active = viewModel.pausableCount
        let paused = viewModel.pausedCount
        let stop = viewModel.cards.stopped
        VStack(spacing: 8) {
            if let stop { stopRow(stop, queued: queued, paused: paused) }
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

    @ViewBuilder
    private func stopRow(_ stop: ParseStop, queued: Int, paused: Int) -> some View {
        if stop.isGate {
            let held = viewModel.cards.filter { $0.waits(for: stop.site) }.count
            row("\(stop.head)，\(held) 个先停着") {
                if HumanCheck.isOffered(site: stop.site) {
                    Button {
                        viewModel.startHumanCheck(url: stop.url, site: stop.site, page: stop.page)
                    } label: {
                        Label("去验证", systemImage: "person.crop.circle.badge.checkmark")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.accent)
                }
            }
        } else {
            row("\(stop.head)，过几分钟再继续") {
                // The other switch would pause, or continue what the user paused too.
                if queued > 0 || viewModel.cards.toContinue(busy: stop.site).count < paused {
                    Button { Task { await viewModel.resumeParsing(busy: stop.site) } } label: {
                        Label("继续解析", systemImage: "play")
                    }
                    .buttonStyle(.bordered)
                }
            }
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
