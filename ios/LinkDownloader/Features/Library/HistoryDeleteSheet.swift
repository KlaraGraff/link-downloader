import CoreKit
import SwiftUI
import UIKit

/// Asks before records are deleted. The system's own alert can't hold a switch, so this is a small sheet.
struct HistoryDeleteSheet: View {
    let plan: HistoryRemovalPlan
    let onDelete: (_ originals: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var originals = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("同时删除原文件", isOn: $originals)
                        .disabled(!plan.hasOriginals)
                        .accessibilityIdentifier("historyDelete.originals")
                } footer: {
                    Text(Self.note(for: plan, originals: originals))
                }
            }
            .navigationTitle("删除 \(plan.count) 条记录？")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("删除", role: .destructive) {
                        onDelete(originals)
                        dismiss()
                    }
                    .tint(.red)
                    .accessibilityIdentifier("historyDelete.confirm")
                }
            }
        }
        .presentationDetents([.height(300), .medium])
        .presentationDragIndicator(.visible)
    }

    static func note(for plan: HistoryRemovalPlan, originals: Bool) -> String {
        var lines: [String] = []
        if !originals, plan.hasOriginals {
            lines.append("只删除记录，原文件留在相册或「文件」App 里。")
        }
        if originals, plan.hasPhotos {
            lines.append("相册里的会移到「最近删除」，系统会再问你一次。")
        }
        if originals, plan.filesOnlyCount > 0 {
            lines.append("有 \(plan.filesOnlyCount) 条只存在「文件」App 里，删除后不能恢复。")
        }
        if originals, plan.hasOriginals {
            lines.append("旧版本下载的，或重复下载过的，可能还有另一份，不会一起删。")
        }
        if plan.incompleteCount > 0 {
            lines.append("有 \(plan.incompleteCount) 条是旧版本存的图片帖子，只能删除记录，图片请到相册里删。")
        }
        if !plan.hasOriginals, plan.incompleteCount == 0 { lines.append("找不到这些记录的原文件，只能删除记录。") }
        return lines.joined(separator: "\n")
    }

    /// Shown after the delete. An alert is for what the user has to know; the rest is a short toast.
    static func result(_ outcome: HistoryRemovalOutcome) -> (message: String, isAlert: Bool) {
        switch outcome.stopped {
        case .cancelled:
            return ("已取消，原文件和记录都还在", false)
        case .noPhotoAccess:
            return ("没有访问「照片」的权限，原文件和记录都还在。可以在系统设置里打开。", true)
        case nil:
            break
        }
        if let first = outcome.kept.first {
            let names = outcome.kept.count == 1 ? "「\(first.title)」" : "「\(first.title)」等 \(outcome.kept.count) 条"
            return ("已删除 \(outcome.removedCount) 条。\(names)没有删掉，记录还在。", true)
        }
        let gone = outcome.alreadyGoneCount > 0 ? "，其中 \(outcome.alreadyGoneCount) 条有原文件没找到" : ""
        return ("已删除 \(outcome.removedCount) 条\(gone)", false)
    }
}

extension View {
    /// What a delete could not do. Attached to the root view, because the history page may be closed by then.
    func historyRemovalAlert(_ state: HistoryRemovalState) -> some View {
        alert(
            state.problem?.stopped == nil ? "没有全部删除" : "没有删除",
            isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } }),
            presenting: state.problem
        ) { outcome in
            if outcome.stopped == .noPhotoAccess {
                Button("打开设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
            Button("好", role: .cancel) {}
        } message: { outcome in
            Text(HistoryDeleteSheet.result(outcome).message)
        }
    }
}
