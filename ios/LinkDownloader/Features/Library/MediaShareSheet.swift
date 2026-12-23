import SwiftUI
import UIKit

/// Shares an item kept in Photos: first copies it out, with a way to cancel, then shows the system share sheet.
struct MediaShareSheet: View {
    let title: String
    /// Owned by the presenter, which deletes the copy once the sheet is gone. Another app's full-screen page
    /// can make this view disappear while that app still reads the file.
    @Binding var export: PreparedMediaExport?
    let prepare: @MainActor (@escaping @Sendable (Double) -> Void) async throws -> PreparedMediaExport
    let onFailure: @MainActor (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var progress: Double = 0

    var body: some View {
        Group {
            if let export {
                ActivityView(url: export.fileURL) { dismiss() }
                    .ignoresSafeArea()
            } else {
                VStack(spacing: 16) {
                    Text("正在从相册取出…")
                        .font(.headline)
                    Text(title)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if progress > 0 {
                        ProgressView(value: min(progress, 1))
                    } else {
                        ProgressView()
                    }
                    Button("取消", role: .cancel) { dismiss() }
                        .buttonStyle(.bordered)
                }
                .padding(24)
            }
        }
        .presentationDetents([.medium, .large])
        .task {
            guard export == nil else { return }
            do {
                let ready = try await prepare { value in
                    Task { @MainActor in progress = value }
                }
                if Task.isCancelled { ready.removeTemporaryCopy() } else { export = ready }
            } catch {
                guard !Task.isCancelled else { return }
                onFailure(error.localizedDescription)
                dismiss()
            }
        }
    }
}

private struct ActivityView: UIViewControllerRepresentable {
    let url: URL
    let onFinish: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { activity, completed, _, _ in
            // Closing one app's own sheet goes back to the list of apps.
            if completed || activity == nil { onFinish() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
