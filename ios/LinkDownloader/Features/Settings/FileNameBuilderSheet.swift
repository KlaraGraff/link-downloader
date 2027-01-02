import CoreKit
import SwiftUI

/// Editor for the file name rule, as `NamingDialog` on Android: nothing changes until 保存.
struct FileNameBuilderSheet: View {
    let onSave: (FileNaming) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @State private var rules: FileNaming
    @State private var custom: FileNaming

    init(rules: FileNaming, onSave: @escaping (FileNaming) -> Void) {
        self.onSave = onSave
        _rules = State(initialValue: rules)
        _custom = State(initialValue: rules.isLegacy ? FileNaming() : rules)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(rules.sample)
                        .accessibilityLabel("命名示例，\(rules.sample)")
                    Picker("格式", selection: usesLegacyNames) {
                        Text("旧版格式").tag(true)
                        Text("自定义组合").tag(false)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("命名示例")
                } footer: {
                    Text("至少选一项。缺项自动跳过，全缺时用标题。只影响新任务。")
                }

                Section {
                    ForEach(FileNaming.Field.allCases, id: \.self) { field in
                        Toggle(isOn: isOn(field)) {
                            Text(field.displayName)
                            if field == .episode {
                                Text("普通合集和播放列表没有集号时，按原顺序编号")
                            }
                        }
                        .disabled(rules.order == [field])
                    }
                } header: {
                    Text("命名项")
                }

                Section {
                    ForEach(rules.order, id: \.self) { field in
                        Text(field.displayName)
                            .deleteDisabled(true)
                            .moveDisabled(rules.order.count < 2)
                    }
                    .onMove { edit(rules.moving(from: $0, to: $1)) }
                } header: {
                    Text("组合排序 · 已开启 \(rules.order.count) 项")
                } footer: {
                    Text(rules.order.count > 1 ? "拖动右侧手柄调整顺序" : "开启两项以上就能调整顺序")
                }
            }
            .environment(\.editMode, .constant(.active))
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("文件命名格式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(rules)
                        dismiss()
                    }
                }
            }
        }
    }

    /// Going back to the own combination restores what was edited last in this sheet.
    private var usesLegacyNames: Binding<Bool> {
        Binding(get: { rules.isLegacy }, set: { rules = $0 ? .legacy : custom })
    }

    private func isOn(_ field: FileNaming.Field) -> Binding<Bool> {
        Binding(
            get: { rules.order.contains(field) },
            set: { if $0 != rules.order.contains(field) { edit(rules.toggling(field)) } }
        )
    }

    private func edit(_ changed: FileNaming) {
        guard changed != rules else { return }
        rules = changed
        custom = changed
    }
}

#Preview {
    FileNameBuilderSheet(rules: FileNaming([.episode, .title, .author])) { _ in }
}
