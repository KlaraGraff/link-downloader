import CoreKit
import SwiftUI

/// Native comments export sheet with options, live progress, stop button, and shareable output (WO-05).
struct CommentsExportSheet: View {
    let media: ParsedMedia
    @Bindable var viewModel: HomeViewModel
    let cardID: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var startFeedbackCount: Int = 0
    @State private var stopFeedbackCount: Int = 0

    private static let maxMainPresets: [(Int, String)] = [
        (100, "100 条"),
        (200, "200 条"),
        (500, "500 条"),
        (1000, "1000 条"),
        (0, "全部")
    ]

    private var isYouTube: Bool {
        HomeFormatting.isYouTube(platform: media.platform, url: media.sourceURL)
    }

    @State private var shareFileURL: URL?

    private var hasExportFormat: Bool {
        viewModel.commentOptions.exportHTML
            || viewModel.commentOptions.exportCSV
            || viewModel.commentOptions.exportXLSX
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(media.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.text)
                            .lineLimit(2)

                        Text(media.commentCount > 0
                             ? "\(media.platform) 显示约 \(HomeFormatting.count(media.commentCount)) 条评论（含回复）"
                             : "评论总数将在开始抓取后获取")
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                    }
                }

                Section("抓取范围") {
                    Picker("主评论条数", selection: $viewModel.commentOptions.maxMainComments) {
                        ForEach(Self.maxMainPresets, id: \.0) { value, label in
                            Text(label).tag(value)
                        }
                    }
                    .disabled(viewModel.isFetchingComments)

                    Toggle("包含楼中楼回复", isOn: $viewModel.commentOptions.includeReplies)
                        .disabled(viewModel.isFetchingComments)

                    if !isYouTube {
                        Toggle("保存评论图片", isOn: $viewModel.commentOptions.includePictures)
                            .disabled(viewModel.isFetchingComments)
                    }
                }

                Section("导出格式") {
                    Toggle("网页版（HTML，图文一体）", isOn: $viewModel.commentOptions.exportHTML)
                        .disabled(viewModel.isFetchingComments)
                    Toggle("Excel 表格（XLSX）", isOn: $viewModel.commentOptions.exportXLSX)
                        .disabled(viewModel.isFetchingComments)
                    Toggle("纯文本表格（CSV）", isOn: $viewModel.commentOptions.exportCSV)
                        .disabled(viewModel.isFetchingComments)
                }

                if isYouTube {
                    Section {
                        SecureField("YouTube Data API v3 密钥（可选）", text: $viewModel.commentOptions.youtubeAPIKey)
                            .disabled(viewModel.isFetchingComments)
                    } header: {
                        Text("YouTube 选项")
                    } footer: {
                        Text("留空使用内置方式抓取；填写官方密钥后时间和点赞数更精确。")
                    }
                }

                statusSection
            }
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .sensoryFeedback(Motion.Feedback.buttonTap, trigger: startFeedbackCount)
            .sensoryFeedback(Motion.Feedback.warning, trigger: stopFeedbackCount)
            .sensoryFeedback(Motion.Feedback.success, trigger: viewModel.commentResult?.key)
            .navigationTitle("导出评论区")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(viewModel.isFetchingComments ? "后台继续" : "关闭") {
                        dismiss()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        Section("抓取状态") {
            if viewModel.isFetchingComments {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(viewModel.isStoppingComments
                             ? "正在停止并保存已抓取的评论…"
                             : (viewModel.commentProgress?.stage ?? "正在抓取评论…"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.text)
                    }

                    if let progress = viewModel.commentProgress {
                        let metrics = progressMetrics(progress)
                        Text(metrics)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                            .contentTransition(.numericText())
                            .animation(
                                Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                                value: metrics
                            )
                    }

                    Button(role: .destructive) {
                        stopFeedbackCount += 1
                        Task { await viewModel.stopCommentsExport() }
                    } label: {
                        Label("停止并保存已抓取内容", systemImage: "stop.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(viewModel.isStoppingComments)
                }
                .padding(.vertical, 4)
            } else {
                if let error = viewModel.commentError, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(palette.error)
                }

                if let result = viewModel.commentResult {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(result.stoppedEarly ? "已提前停止并保存" : "评论导出完成", systemImage: "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.ok)

                        Text("主评论 \(result.mainCount) 条 · 楼中楼 \(result.subCount) 条" + (result.pictureCount > 0 ? " · 图片 \(result.pictureCount) 张" : ""))
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)

                        if result.stoppedEarly, let reason = result.notes.first {
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                        }

                        Text("保存位置：「文件」App / 链接解析下载器 / 评论 / \(result.folderName)")
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)

                        if let shareFileURL {
                            ShareLink(item: shareFileURL) {
                                Label("分享导出文件", systemImage: "square.and.arrow.up")
                            }
                            .padding(.top, 2)
                        }
                    }
                    .padding(.vertical, 4)
                    .task(id: "\(result.outputDirectory)|\(result.files.count)") {
                        let resolved = await Task.detached(priority: .utility) {
                            Self.firstExistingExportFile(from: result)
                        }.value
                        guard !Task.isCancelled else { return }
                        shareFileURL = resolved
                    }
                }

                Button {
                    startFeedbackCount += 1
                    Task {
                        await viewModel.startCommentsExport(for: cardID)
                    }
                } label: {
                    Label(viewModel.commentResult == nil ? "开始抓取评论" : "重新抓取评论", systemImage: "text.bubble.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)
                .disabled(!hasExportFormat)

                if !hasExportFormat {
                    Text("请至少选择一种导出格式。")
                        .font(.caption)
                        .foregroundStyle(palette.error)
                }
            }
        }
    }

    private func progressMetrics(_ progress: CommentProgress) -> String {
        var parts = ["主评论 \(progress.fetchedMain)"]
        if progress.fetchedSub > 0 { parts.append("楼中楼 \(progress.fetchedSub)") }
        if progress.fetchedPictures > 0 { parts.append("图片 \(progress.fetchedPictures)") }
        return parts.joined(separator: " · ")
    }

    private nonisolated static func firstExistingExportFile(from result: CommentFetchResult) -> URL? {
        let dir = URL(fileURLWithPath: result.outputDirectory)
        for key in ["html", "xlsx", "csv"] {
            if let name = result.files[key], !name.isEmpty {
                let candidate = dir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }
}
