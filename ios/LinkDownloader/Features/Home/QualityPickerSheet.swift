import CoreKit
import SwiftUI

/// Native quality/format picker sheet (`.presentationDetents([.medium, .large])`, PLAN.md §2 / WO-05).
struct QualityPickerSheet: View {
    let media: ParsedMedia
    let selectedIndex: Int
    let pickedImages: Set<Int>?
    let onSelect: (Int) -> Void
    let onOpenLogin: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @State private var selectionTriggerCount: Int = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(media.formatRows(selected: selectedIndex), id: \.self) { index in
                        let option = media.options[index]
                        Button {
                            selectionTriggerCount += 1
                            onSelect(index)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: iconName(for: option.kind))
                                    .font(.body)
                                    .foregroundStyle(index == selectedIndex ? palette.accent : palette.textSecondary)
                                    .frame(width: 24)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(HomeFormatting.optionDisplayLabel(option: option, media: media, pickedImages: pickedImages))
                                        .font(.body.weight(index == selectedIndex ? .semibold : .regular))
                                        .foregroundStyle(palette.text)
                                        .multilineTextAlignment(.leading)

                                    HStack(spacing: 8) {
                                        if !option.container.isEmpty {
                                            Text(option.container.uppercased())
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(palette.textSecondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(palette.subtle, in: Capsule())
                                        }
                                        if let size = option.sizeBytes, size > 0 {
                                            Text(HomeFormatting.bytes(size))
                                                .font(.caption)
                                                .foregroundStyle(palette.textTertiary)
                                        }
                                        if option.streamCount > 1 {
                                            Text("音画直通合并")
                                                .font(.caption)
                                                .foregroundStyle(palette.textTertiary)
                                        }
                                        if !option.gallerySaveLabel.isEmpty {
                                            Text(option.gallerySaveLabel)
                                                .font(.caption)
                                                .foregroundStyle(palette.info)
                                        }
                                    }
                                }

                                Spacer()

                                if index == selectedIndex {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(palette.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(index == selectedIndex ? palette.tintAccent : palette.surface)
                    }
                } header: {
                    Text(media.title)
                        .lineLimit(2)
                        .textCase(nil)
                } footer: {
                    if !media.lockedFormatsNote.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("🔒 \(media.lockedFormatsNote)")
                                .font(.footnote)
                                .foregroundStyle(palette.textTertiary)
                            Button("前往登录解锁更多清晰度") {
                                dismiss()
                                onOpenLogin()
                            }
                            .font(.footnote.weight(.medium))
                        }
                        .padding(.top, 4)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .sensoryFeedback(Motion.Feedback.buttonTap, trigger: selectionTriggerCount)
            .navigationTitle("选择清晰度")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func iconName(for kind: MediaOptionKind) -> String {
        switch kind {
        case .video: return "film"
        case .audio: return "waveform"
        case .gallery: return "photo.on.rectangle.angled"
        }
    }
}
