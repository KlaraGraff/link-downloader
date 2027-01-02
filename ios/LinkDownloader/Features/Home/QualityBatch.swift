import CoreKit
import SwiftUI

extension MediaOption {
    /// Original or high-bitrate version of its resolution.
    var isHighBitrate: Bool { original == true || premium == true }
}

extension HomeResultCard {
    /// Parsed, and a video (not audio, pictures or a short preview) is selected now.
    var canSetQuality: Bool {
        guard let media = parsedMedia, !media.isGallery, media.options.first?.isVideo == true,
              let option = selectedOption else { return false }
        return option.isVideo && option.preview != true
    }
}

/// One quality for all parsed videos, as `QualityBatch.kt` on Android.
struct QualityBatch: Equatable {
    struct Pick: Equatable {
        let cardID: String
        let options: [MediaOption]
        let before: Int
        let index: Int

        var option: MediaOption { options[index] }
    }

    let picks: [Pick]
    let cap: Int
    let saveData: Bool

    @MainActor
    init(cards: [HomeResultCard], cap: Int, saveData: Bool) {
        self.cap = cap
        self.saveData = saveData
        picks = cards.filter(\.canSetQuality).map { card in
            let options = card.parsedMedia?.options ?? []
            return Pick(
                cardID: card.id,
                options: options,
                before: options.indices.contains(card.selectedOptionIndex) ? card.selectedOptionIndex : 0,
                index: HomeFormatting.bestOptionIndex(in: options, maxResolution: cap, saveData: saveData)
            )
        }
    }

    private var changed: [Pick] { picks.filter { $0.before != $0.index } }
    var adjustments: Int { changed.count }
    var bytes: Int64 { picks.reduce(0) { $0 + max(0, $1.option.sizeBytes ?? 0) } }
    var unknown: Int { picks.filter { ($0.option.sizeBytes ?? 0) <= 0 }.count }
    var above: Int { picks.filter { cap > 0 && $0.option.resolution > cap }.count }

    /// Nil when one of the sizes is not known.
    var byteChange: Int64? {
        var total: Int64 = 0
        for pick in changed {
            guard let old = pick.options[pick.before].sizeBytes, old > 0,
                  let new = pick.option.sizeBytes, new > 0 else { return nil }
            total += new - old
        }
        return total
    }

    var summary: String {
        "\(picks.count) 个视频 · " + (adjustments > 0 ? "将调整 \(adjustments) 个" : "与当前选择相同")
    }

    var sizeLine: String {
        guard bytes > 0 else { return "" }
        let size = (unknown > 0 ? "已知约 " : "共约 ") + HomeFormatting.bytes(bytes)
        let change = byteChange ?? 0
        if change < 0 { return size + " · 预计少下 " + HomeFormatting.bytes(-change) }
        if change > 0 { return size + " · 预计多下 " + HomeFormatting.bytes(change) }
        return size
    }

    var breakdown: [String] {
        Dictionary(grouping: picks, by: \.option.resolution).sorted { $0.key > $1.key }.map { resolution, group in
            let original = group.filter { $0.option.original == true }.count
            let premium = group.filter { $0.option.original != true && $0.option.premium == true }.count
            let counts = [("原画", original), ("高码率", premium), ("普通", group.count - original - premium)]
                .filter { $0.1 > 0 }
                .map { "\($0.0) \($0.1) 个" }
                .joined(separator: " · ")
            return (resolution > 0 ? "\(resolution)p" : "分辨率未知") + "   " + counts
        }
    }
}

extension HomeViewModel {
    var canSetBatchQuality: Bool { cards.count > 1 && cards.contains(where: \.canSetQuality) }

    /// False when the cards changed since the preview: an old index could select another version.
    func apply(_ batch: QualityBatch) -> Bool {
        guard batch == QualityBatch(cards: cards, cap: batch.cap, saveData: batch.saveData) else { return false }
        for pick in batch.picks { selectOption(cardID: pick.cardID, optionIndex: pick.index) }
        return true
    }
}

struct BatchQualitySheet: View {
    let viewModel: HomeViewModel
    let onMessage: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @State private var cap = 0
    @State private var saveData = false

    private static let caps = [0, 2160, 1440, 1080, 720, 480, 360]

    var body: some View {
        let batch = QualityBatch(cards: viewModel.cards, cap: cap, saveData: saveData)
        NavigationStack {
            Form {
                Section {
                    Picker("分辨率上限", selection: $cap) {
                        ForEach(Self.caps, id: \.self) { Text($0 == 0 ? "不限" : "\($0)p").tag($0) }
                    }
                    Picker("同档优先", selection: $saveData) {
                        Text("原画优先").tag(false)
                        Text("省流优先").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                } footer: {
                    Text(saveData ? "上限内选最高档。同档优先普通版，只有原画也不降档。" : "上限内选最高档。同档优先原画或高码率版。")
                }
                .listRowBackground(palette.surface)

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(batch.summary)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.text)
                        if !batch.sizeLine.isEmpty { Text(batch.sizeLine) }
                        ForEach(batch.breakdown, id: \.self) { Text($0) }
                        if batch.unknown > 0 { Text("\(batch.unknown) 个大小未知") }
                        if batch.above > 0 {
                            Text("\(batch.above) 个超过上限，已选最低档").foregroundStyle(palette.accent)
                        }
                    }
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(palette.textSecondary)
                } footer: {
                    Text("只改这批视频，不改默认设置。之后仍可逐个调整。")
                }
                .listRowBackground(palette.surface)
            }
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("批量画质")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        if viewModel.apply(batch) {
                            dismiss()
                            onMessage("已为 \(batch.picks.count) 个视频选择画质")
                        } else {
                            onMessage("视频列表有变化，请重新确认")
                        }
                    }
                    .disabled(batch.picks.isEmpty)
                }
            }
        }
    }
}
