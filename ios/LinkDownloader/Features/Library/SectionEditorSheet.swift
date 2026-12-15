import CoreKit
import SwiftUI

/// Native sheet for creating, editing, hiding/showing built-in sections, and deleting custom sections.
struct SectionEditorSheet: View {
    @Bindable var viewModel: LibraryViewModel
    let onSectionsChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppRouter.self) private var router

    @State private var isCreatingNew: Bool = false
    @State private var editingSection: LibrarySection?
    @State private var pendingDeleteSection: LibrarySection?
    @State private var selectionFeedbackTrigger: Int = 0
    @State private var successFeedbackTrigger: Int = 0
    @State private var warningFeedbackTrigger: Int = 0

    static let iconChoices: [String] = [
        "folder", "star", "film", "music.note",
        "bookmark", "heart", "externaldrive", "tray.full",
        "archivebox", "bolt", "tag", "sparkles",
        "play.rectangle", "photo.on.rectangle", "doc.text", "paperplane"
    ]

    var body: some View {
        NavigationStack {
            List {
                sectionListGroup(title: "视频分区", kind: .video)
                sectionListGroup(title: "网盘分区", kind: .pan)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("管理分区")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isCreatingNew = true
                    } label: {
                        Label("新建分区", systemImage: "plus")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .sensoryFeedback(Motion.Feedback.selection, trigger: selectionFeedbackTrigger)
            .sensoryFeedback(Motion.Feedback.success, trigger: successFeedbackTrigger)
            .sensoryFeedback(Motion.Feedback.warning, trigger: warningFeedbackTrigger)
            .sheet(isPresented: $isCreatingNew) {
                SectionFormSheet(
                    title: "新建分区",
                    initialName: "",
                    initialIcon: "folder",
                    initialKind: .video,
                    allowKindSelection: true
                ) { name, icon, kind in
                    Task {
                        do {
                            try await viewModel.createSection(name: name, iconName: icon, kind: kind)
                            onSectionsChanged()
                            successFeedbackTrigger += 1
                            router.showToast("已创建分区「\(name)」")
                        } catch {
                            router.showToast("创建分区失败：\(error.localizedDescription)")
                        }
                    }
                }
            }
            .sheet(item: $editingSection) { section in
                SectionFormSheet(
                    title: "编辑分区",
                    initialName: section.name,
                    initialIcon: section.iconName,
                    initialKind: section.kind,
                    allowKindSelection: false
                ) { name, icon, _ in
                    Task {
                        do {
                            try await viewModel.updateSection(id: section.id, name: name, iconName: icon)
                            onSectionsChanged()
                            successFeedbackTrigger += 1
                            router.showToast("已更新分区")
                        } catch {
                            router.showToast("更新分区失败：\(error.localizedDescription)")
                        }
                    }
                }
            }
            .confirmationDialog(
                "删除分区「\(pendingDeleteSection?.name ?? "")」？",
                isPresented: Binding(
                    get: { pendingDeleteSection != nil },
                    set: { if !$0 { pendingDeleteSection = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除分区", role: .destructive) {
                    guard let target = pendingDeleteSection else { return }
                    pendingDeleteSection = nil
                    warningFeedbackTrigger += 1
                    Task {
                        do {
                            try await viewModel.deleteSection(id: target.id)
                            onSectionsChanged()
                            router.showToast("已删除分区")
                        } catch {
                            router.showToast("删除失败：\(error.localizedDescription)")
                        }
                    }
                }
                Button("取消", role: .cancel) {
                    pendingDeleteSection = nil
                }
            } message: {
                Text("分区内的历史记录会保留，不会被删除。")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(24)
    }

    @ViewBuilder
    private func sectionListGroup(title: String, kind: SectionKind) -> some View {
        let items = viewModel.sections.filter { $0.kind == kind }
        Section(title) {
            if items.isEmpty {
                Text("暂无\(title)")
                    .font(.footnote)
                    .foregroundStyle(palette.textTertiary)
                    .listRowBackground(palette.surface)
            } else {
                ForEach(items) { section in
                    sectionRow(section)
                        .listRowBackground(palette.surface)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if !section.isBuiltin {
                                Button(role: .destructive) {
                                    pendingDeleteSection = section
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                            Button {
                                editingSection = section
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            .tint(palette.accent)
                        }
                }
            }
        }
    }

    private func sectionRow(_ section: LibrarySection) -> some View {
        HStack(spacing: 12) {
            SectionIconView(
                iconKey: section.iconName,
                size: 17,
                fallbackColor: section.isHidden ? palette.textQuaternary : palette.accent,
                preferBrandColor: !section.isHidden
            )
            .frame(width: 26)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(section.name)
                        .foregroundStyle(section.isHidden ? palette.textTertiary : palette.text)
                    if section.isBuiltin {
                        Text("内置")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.textTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.subtle, in: Capsule())
                    }
                }
                Text("\(section.itemCount) 条记录")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
            }

            Spacer()

            if section.isBuiltin {
                Button {
                    Task {
                        do {
                            try await viewModel.setSectionHidden(id: section.id, hidden: !section.isHidden)
                            onSectionsChanged()
                            selectionFeedbackTrigger += 1
                        } catch {
                            router.showToast("切换显示状态失败：\(error.localizedDescription)")
                        }
                    }
                } label: {
                    Image(systemName: section.isHidden ? "eye.slash" : "eye")
                        .foregroundStyle(section.isHidden ? palette.textTertiary : palette.accent)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(section.isHidden ? "显示内置分区" : "隐藏内置分区")
            }

            Button {
                editingSection = section
            } label: {
                Image(systemName: "pencil")
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("编辑分区")

            if !section.isBuiltin {
                Button(role: .destructive) {
                    pendingDeleteSection = section
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(palette.error)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除分区")
            }
        }
        .padding(.vertical, 2)
    }
}

private struct SectionFormSheet: View {
    let title: String
    let allowKindSelection: Bool
    let onSave: (String, String, SectionKind) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette

    @State private var name: String
    @State private var iconName: String
    @State private var kind: SectionKind
    @State private var iconSelectCount: Int = 0

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    init(
        title: String,
        initialName: String,
        initialIcon: String,
        initialKind: SectionKind,
        allowKindSelection: Bool,
        onSave: @escaping (String, String, SectionKind) -> Void
    ) {
        self.title = title
        self.allowKindSelection = allowKindSelection
        self.onSave = onSave
        _name = State(initialValue: initialName)
        _iconName = State(initialValue: initialIcon.isEmpty ? "folder" : initialIcon)
        _kind = State(initialValue: initialKind)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("分区名称") {
                    TextField("输入分区名称", text: $name)
                        .submitLabel(.done)
                }

                if allowKindSelection {
                    Section("分区类型") {
                        Picker("类型", selection: $kind) {
                            Text("视频分区").tag(SectionKind.video)
                            Text("网盘分区").tag(SectionKind.pan)
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section("选择图标") {
                    let availableIcons: [String] = SectionEditorSheet.iconChoices.contains(iconName)
                        ? SectionEditorSheet.iconChoices
                        : [iconName] + SectionEditorSheet.iconChoices
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(availableIcons, id: \.self) { symbol in
                            let selected = iconName == symbol
                            Button {
                                iconName = symbol
                                iconSelectCount += 1
                            } label: {
                                SectionIconView(
                                    iconKey: symbol,
                                    size: 19,
                                    fallbackColor: selected ? palette.onAccent : palette.textSecondary,
                                    preferBrandColor: !selected
                                )
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(
                                    selected ? palette.accent : palette.subtle,
                                    in: RoundedRectangle(cornerRadius: 10)
                                )
                            }
                            .buttonStyle(ClaudePressButtonStyle())
                            .accessibilityLabel(symbol)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .sensoryFeedback(Motion.Feedback.selection, trigger: iconSelectCount)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(name.trimmingCharacters(in: .whitespacesAndNewlines), iconName, kind)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(24)
    }
}
