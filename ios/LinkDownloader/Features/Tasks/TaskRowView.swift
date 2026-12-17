import CoreKit
import SwiftUI

/// Single download task row observing ONLY its own `@Observable TaskRowModel` (PLAN.md §6 / WO-05).
struct TaskRowView: View {
    let row: TaskRowModel

    let onPause: () -> Void
    let onResume: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void
    let onOpen: () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var actionFeedbackCount: Int = 0
    @State private var warningFeedbackCount: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow
            progressBar
            statusAndActionsRow
            if let message = supplementaryMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(row.isFailed ? palette.error : palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
        .sensoryFeedback(Motion.Feedback.buttonTap, trigger: actionFeedbackCount)
        .sensoryFeedback(Motion.Feedback.warning, trigger: warningFeedbackCount)
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if row.isPausable {
                Button {
                    actionFeedbackCount += 1
                    onPause()
                } label: {
                    Label("暂停", systemImage: "pause.fill")
                }
                .tint(palette.warning)
            } else if row.isPaused {
                Button {
                    actionFeedbackCount += 1
                    onResume()
                } label: {
                    Label("继续", systemImage: "play.fill")
                }
                .tint(palette.accent)
            } else if row.isFailed {
                Button {
                    actionFeedbackCount += 1
                    onRetry()
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                }
                .tint(palette.accent)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if row.isActive {
                if row.isCancellable {
                    Button(role: .destructive) {
                        warningFeedbackCount += 1
                        onCancel()
                    } label: {
                        Label("取消", systemImage: "xmark.circle")
                    }
                }
            } else {
                Button(role: .destructive) {
                    warningFeedbackCount += 1
                    onRemove()
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
    }

    // MARK: - Subviews

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.text)
                .lineLimit(2)

            HStack(spacing: 6) {
                Text(row.platform)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.subtle, in: Capsule())

                if !row.detailLabel.isEmpty && row.detailLabel != row.platform {
                    Text(row.detailLabel)
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var progressBar: some View {
        if row.isIndeterminate {
            ProgressView()
                .progressViewStyle(.linear)
                .tint(accentTintColor)
        } else {
            ProgressView(value: row.isCompleted ? 1.0 : row.fractionCompleted, total: 1.0)
                .progressViewStyle(.linear)
                .tint(accentTintColor)
                .animation(
                    Motion.resolve(Motion.progressBar, reduceMotion: reduceMotion),
                    value: row.isCompleted ? 1.0 : row.fractionCompleted
                )
        }
    }

    private var statusAndActionsRow: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                let statusText = primaryStatusLine
                Text(statusText)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(accentTintColor)
                    .lineLimit(2)
                    .contentTransition(.numericText())
                    .animation(
                        Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                        value: statusText
                    )

                let metrics = metricsLine
                if !metrics.isEmpty {
                    Text(metrics)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(1)
                        .contentTransition(.numericText())
                        .animation(
                            Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                            value: metrics
                        )
                }
            }

            Spacer(minLength: 4)

            actionButtons
                .animation(
                    Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion),
                    value: row.statusLabel
                )
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 8) {
            if row.isActive {
                if row.isPausable {
                    Button {
                        actionFeedbackCount += 1
                        onPause()
                    } label: {
                        Image(systemName: "pause.fill")
                            .font(.caption.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .background(palette.subtle, in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ClaudePressButtonStyle())
                    .foregroundStyle(palette.textSecondary)
                    .accessibilityLabel("暂停下载")
                }

                if row.isCancellable {
                    Button {
                        warningFeedbackCount += 1
                        onCancel()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .background(palette.subtle, in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ClaudePressButtonStyle())
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityLabel("取消下载")
                } else if row.isFinishing {
                    Text("收尾中")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.info)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(palette.info.opacity(0.12), in: Capsule())
                }
            } else if row.isPaused {
                Button {
                    warningFeedbackCount += 1
                    onCancel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 34, height: 34)
                        .background(palette.subtle, in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ClaudePressButtonStyle())
                .foregroundStyle(palette.textTertiary)
                .accessibilityLabel("取消任务")

                Button {
                    actionFeedbackCount += 1
                    onResume()
                } label: {
                    Label("继续", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)
                .controlSize(.small)
            } else if row.isCompleted {
                if let shareURL = row.shareFileURL {
                    ShareLink(item: shareURL) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .background(palette.subtle, in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ClaudePressButtonStyle())
                    .foregroundStyle(palette.textSecondary)
                    .accessibilityLabel("分享文件")
                }

                if row.savedURI != nil {
                    Button {
                        actionFeedbackCount += 1
                        onOpen()
                    } label: {
                        Label("打开", systemImage: "play.circle.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.primary)
                    .controlSize(.small)
                }
            } else if row.isFailed {
                Button {
                    warningFeedbackCount += 1
                    onRemove()
                } label: {
                    Image(systemName: "trash")
                        .font(.caption.weight(.semibold))
                        .frame(width: 34, height: 34)
                        .background(palette.subtle, in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ClaudePressButtonStyle())
                .foregroundStyle(palette.textTertiary)
                .accessibilityLabel("删除失败任务")

                Button {
                    actionFeedbackCount += 1
                    onRetry()
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button {
                    warningFeedbackCount += 1
                    onRemove()
                } label: {
                    Label("删除", systemImage: "trash")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Formatting

    private var accentTintColor: Color {
        if row.isCompleted { return palette.ok }
        if row.isFailed { return palette.error }
        if row.isCancelled { return palette.textQuaternary }
        if row.isPaused { return palette.warning }
        if row.downloadStatus == .burning { return palette.accent }
        if row.isIndeterminate { return palette.info }
        return palette.brand
    }

    var primaryStatusLine: String {
        if row.isCompleted {
            if let whereSaved = row.savedWhere, !whereSaved.isEmpty {
                return "已完成 · 已保存到 \(whereSaved)"
            }
            return "已完成"
        }
        if row.isPaused {
            return row.heldByNetwork ? "已暂停 · 等连上 Wi-Fi" : "已暂停"
        }
        if row.isActive && !row.isIndeterminate {
            let clamped = min(max(row.fractionCompleted, 0), 1)
            let pct = Int((clamped * 100 + 1e-9).rounded(.down))
            let stage = row.stageLabel.isEmpty ? row.statusLabel : row.stageLabel
            if pct > 0 || row.downloadStatus == .merging {
                return "\(stage) \(pct)%"
            }
            return stage
        }
        return row.stageLabel.isEmpty ? row.statusLabel : row.stageLabel
    }

    var metricsLine: String {
        var parts: [String] = []
        if let total = row.totalBytes, total > 0 {
            if row.isCompleted {
                parts.append(HomeFormatting.bytes(total))
            } else {
                let doneText = row.downloadedBytes > 0 ? HomeFormatting.bytes(row.downloadedBytes) : "0 B"
                parts.append("\(doneText) / \(HomeFormatting.bytes(total))")
            }
        } else if row.downloadedBytes > 0 && !row.isCompleted {
            parts.append("已下 \(HomeFormatting.bytes(row.downloadedBytes))")
        }

        if row.isActive && row.speedBytesPerSecond > 0 {
            parts.append(HomeFormatting.speed(row.speedBytesPerSecond))
        }
        return parts.joined(separator: " · ")
    }

    private var supplementaryMessage: String? {
        if row.isFailed, let error = row.errorMessage, !error.isEmpty {
            return error
        }
        if let note = row.note, !note.isEmpty {
            return note
        }
        return nil
    }
}
