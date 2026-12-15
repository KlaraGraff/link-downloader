import CoreKit
import MediaKit
import SwiftUI
import UIKit

/// Native sheet displaying `history_details` rows plus AVFoundation codec/bitrate/HDR metadata.
struct HistoryDetailSheet: View {
    let item: HistoryItem
    let rows: [HistoryDetailRow]?
    let mediaInfo: MediaFileInfo?
    let isLoading: Bool
    let errorMessage: String?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(AppRouter.self) private var router

    @State private var copySuccessCount: Int = 0

    var body: some View {
        NavigationStack {
            List {
                headerSection

                if let mediaInfo, hasTechnicalSpecs(mediaInfo) {
                    mediaSpecsSection(mediaInfo)
                }

                detailsSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .sensoryFeedback(Motion.Feedback.success, trigger: copySuccessCount)
            .navigationTitle("详细信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("复制全部") {
                        copyAllDetails()
                    }
                    .disabled(isLoading || (rows?.isEmpty ?? true))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(24)
    }

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(item.title)
                    .font(.headline)
                    .foregroundStyle(palette.text)
                    .textSelection(.enabled)

                HStack(spacing: 8) {
                    if !item.platform.isEmpty {
                        detailPill(item.platform, tint: palette.accent, bg: palette.tintAccent)
                    }
                    if !item.quality.isEmpty {
                        detailPill(item.quality, tint: palette.textSecondary, bg: palette.subtle)
                    }
                    if item.sizeBytes > 0 {
                        detailPill(LibraryViewModel.formatBytes(item.sizeBytes), tint: palette.textSecondary, bg: palette.subtle)
                    }
                    if !item.exists {
                        detailPill("文件缺失", tint: palette.error, bg: palette.error.opacity(0.14))
                    }
                }

                if !item.uploader.isEmpty {
                    Label(item.uploader, systemImage: "person.circle")
                        .font(.subheadline)
                        .foregroundStyle(palette.textSecondary)
                }
            }
            .padding(.vertical, 4)
            .listRowBackground(palette.surface)
        }
    }

    private func mediaSpecsSection(_ info: MediaFileInfo) -> some View {
        Section("媒体编码与规格") {
            if info.width > 0 && info.height > 0 {
                specRow(label: "分辨率", value: "\(info.width) × \(info.height)")
            }
            if info.frameRate > 0 {
                specRow(label: "帧率", value: String(format: "%.2g fps", info.frameRate))
            }
            if !info.videoCodecFourCC.isEmpty {
                specRow(label: "视频编码", value: readableVideoCodec(info.videoCodecFourCC))
            }
            if !info.audioCodecFourCC.isEmpty {
                specRow(label: "音频编码", value: readableAudioCodec(info.audioCodecFourCC))
            }
            if info.bitrateBitsPerSecond > 0 {
                specRow(label: "码率", value: formatBitrate(info.bitrateBitsPerSecond))
            }
            if info.durationSeconds > 0 {
                specRow(label: "时长", value: formatDuration(info.durationSeconds))
            }
            if info.hasDolbyVisionDVCC {
                specRow(label: "动态范围", value: "杜比视界 (Dolby Vision)", badgeColor: palette.brand)
            } else if info.isHDR {
                specRow(label: "动态范围", value: "HDR", badgeColor: palette.brand)
            }
            if !info.isPlayable {
                specRow(label: "系统播放", value: "不支持原生硬解（已保存为本地文件）", badgeColor: palette.warning)
            }
        }
    }

    @ViewBuilder
    private var detailsSection: some View {
        Section("记录详情") {
            if isLoading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在读取详细信息…")
                        .foregroundStyle(palette.textSecondary)
                }
                .listRowBackground(palette.surface)
            } else if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(palette.error)
                    .listRowBackground(palette.surface)
            } else if let rows, !rows.isEmpty {
                ForEach(rows) { row in
                    detailRowView(row)
                        .listRowBackground(palette.surface)
                }
            } else {
                Text("暂无更多元数据")
                    .foregroundStyle(palette.textTertiary)
                    .listRowBackground(palette.surface)
            }
        }
    }

    @ViewBuilder
    private func detailRowView(_ row: HistoryDetailRow) -> some View {
        if row.kind == "long" {
            VStack(alignment: .leading, spacing: 6) {
                Text(row.label)
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
                Text(row.value)
                    .font(.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)
        } else if row.kind == "url", let url = URL(string: row.value) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.label)
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
                Link(row.value, destination: url)
                    .font(.subheadline)
                    .foregroundStyle(palette.accent)
                    .lineLimit(3)
            }
            .padding(.vertical, 2)
        } else {
            HStack(alignment: .top, spacing: 12) {
                Text(row.label)
                    .font(.subheadline)
                    .foregroundStyle(palette.textTertiary)
                    .frame(minWidth: 74, alignment: .leading)
                Spacer(minLength: 8)
                Text(row.value)
                    .font(.subheadline)
                    .foregroundStyle(palette.text)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)
        }
    }

    private func specRow(label: String, value: String, badgeColor: Color? = nil) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(palette.textTertiary)
            Spacer()
            if let badgeColor {
                Text(value)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(badgeColor.opacity(0.14), in: Capsule())
            } else {
                Text(value)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(palette.text)
                    .textSelection(.enabled)
            }
        }
        .listRowBackground(palette.surface)
    }

    private func detailPill(_ text: String, tint: Color, bg: Color) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(bg, in: Capsule())
    }

    private func hasTechnicalSpecs(_ info: MediaFileInfo) -> Bool {
        info.width > 0 || !info.videoCodecFourCC.isEmpty || !info.audioCodecFourCC.isEmpty
            || info.bitrateBitsPerSecond > 0 || info.isHDR || info.hasDolbyVisionDVCC
    }

    private func readableVideoCodec(_ fourCC: String) -> String {
        let lower = fourCC.lowercased()
        switch lower {
        case "avc1", "avc3", "h264": return "H.264 (\(fourCC))"
        case "hvc1", "hev1", "hevc", "h265": return "H.265 / HEVC (\(fourCC))"
        case "av01", "av1": return "AV1 (\(fourCC))"
        case "dvh1", "dvhe": return "Dolby Vision HEVC (\(fourCC))"
        default: return fourCC.uppercased()
        }
    }

    private func readableAudioCodec(_ fourCC: String) -> String {
        let lower = fourCC.lowercased()
        switch lower {
        case "mp4a", "aac": return "AAC (\(fourCC))"
        case "opus": return "Opus"
        case "flac": return "FLAC"
        case "ac-3", "ec-3": return "Dolby Audio (\(fourCC))"
        default: return fourCC.uppercased()
        }
    }

    private func formatBitrate(_ bps: Int64) -> String {
        if bps >= 1_000_000 {
            return String(format: "%.2f Mbps", Double(bps) / 1_000_000.0)
        }
        return String(format: "%.0f kbps", Double(bps) / 1_000.0)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private func copyAllDetails() {
        var lines: [String] = [item.title]
        if let info = mediaInfo, hasTechnicalSpecs(info) {
            var specs: [String] = []
            if info.width > 0 && info.height > 0 { specs.append("\(info.width)×\(info.height)") }
            if !info.videoCodecFourCC.isEmpty { specs.append(readableVideoCodec(info.videoCodecFourCC)) }
            if info.bitrateBitsPerSecond > 0 { specs.append(formatBitrate(info.bitrateBitsPerSecond)) }
            if info.hasDolbyVisionDVCC { specs.append("杜比视界") } else if info.isHDR { specs.append("HDR") }
            if !specs.isEmpty { lines.append("媒体规格：\(specs.joined(separator: " · "))") }
        }
        for row in rows ?? [] {
            if row.kind == "long" {
                lines.append("\(row.label)：\n\(row.value)")
            } else {
                lines.append("\(row.label)：\(row.value)")
            }
        }
        UIPasteboard.general.string = lines.joined(separator: "\n")
        copySuccessCount += 1
        router.showToast("已复制全部详细信息")
    }
}
