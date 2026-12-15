import CoreKit
import SwiftUI

/// Native clip range selector sheet with sliders + precise H/M/S inputs (WO-05).
struct ClipRangeSheet: View {
    let media: ParsedMedia
    let selectedOptionTag: String
    let initialRange: TimeRangeSeconds?
    let onConfirm: (TimeRangeSeconds) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var startSeconds: Double
    @State private var endSeconds: Double

    @State private var startHourText: String = "00"
    @State private var startMinuteText: String = "00"
    @State private var startSecondText: String = "00"

    @State private var endHourText: String = "00"
    @State private var endMinuteText: String = "00"
    @State private var endSecondText: String = "00"
    @State private var sliderFeedbackCount: Int = 0
    @State private var confirmFeedbackCount: Int = 0
    @FocusState private var isNumberFieldFocused: Bool

    private var totalDuration: Double {
        max(0, media.durationSeconds ?? 0)
    }

    private var showsHoursField: Bool {
        totalDuration >= 3600 || totalDuration <= 0
    }

    init(
        media: ParsedMedia,
        selectedOptionTag: String,
        initialRange: TimeRangeSeconds?,
        onConfirm: @escaping (TimeRangeSeconds) -> Void
    ) {
        self.media = media
        self.selectedOptionTag = selectedOptionTag
        self.initialRange = initialRange
        self.onConfirm = onConfirm

        let total = max(0, media.durationSeconds ?? 0)
        let defaultStart = initialRange?.start ?? 0
        let defaultEnd = initialRange?.end ?? (total > 0 ? total : 60)
        _startSeconds = State(initialValue: defaultStart)
        _endSeconds = State(initialValue: defaultEnd)

        let long = total >= 3600 || total <= 0
        let sParts = Self.split(seconds: Int(defaultStart), includeHours: long)
        let eParts = Self.split(seconds: Int(defaultEnd), includeHours: long)
        _startHourText = State(initialValue: sParts.0)
        _startMinuteText = State(initialValue: sParts.1)
        _startSecondText = State(initialValue: sParts.2)
        _endHourText = State(initialValue: eParts.0)
        _endMinuteText = State(initialValue: eParts.1)
        _endSecondText = State(initialValue: eParts.2)
    }

    private var validationError: String? {
        ClipRangeValidator.validate(start: startSeconds, end: endSeconds, totalDuration: media.durationSeconds)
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

                        HStack(spacing: 8) {
                            if totalDuration > 0 {
                                Text("总长 \(HomeFormatting.clock(totalDuration))")
                            }
                            if !selectedOptionTag.isEmpty {
                                Text("清晰度：\(selectedOptionTag)")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                    }
                }

                if totalDuration > 1 {
                    Section("拖动起止位置") {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("开始")
                                    .font(.subheadline)
                                    .foregroundStyle(palette.textSecondary)
                                Spacer()
                                Text(HomeFormatting.clock(startSeconds))
                                    .font(.subheadline.monospacedDigit().weight(.medium))
                                    .foregroundStyle(palette.text)
                                    .contentTransition(.numericText())
                                    .animation(
                                        Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                                        value: startSeconds
                                    )
                            }
                            Slider(
                                value: Binding(
                                    get: { min(startSeconds, totalDuration) },
                                    set: { newVal in
                                        let rounded = newVal.rounded()
                                        if rounded != startSeconds {
                                            startSeconds = rounded
                                            sliderFeedbackCount += 1
                                            syncFieldsFromStart()
                                        }
                                    }
                                ),
                                in: 0...max(1, totalDuration),
                                step: 1
                            )
                            .tint(palette.accent)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("结束")
                                    .font(.subheadline)
                                    .foregroundStyle(palette.textSecondary)
                                Spacer()
                                Text(HomeFormatting.clock(endSeconds))
                                    .font(.subheadline.monospacedDigit().weight(.medium))
                                    .foregroundStyle(palette.text)
                                    .contentTransition(.numericText())
                                    .animation(
                                        Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                                        value: endSeconds
                                    )
                            }
                            Slider(
                                value: Binding(
                                    get: { min(endSeconds, totalDuration) },
                                    set: { newVal in
                                        let rounded = newVal.rounded()
                                        if rounded != endSeconds {
                                            endSeconds = rounded
                                            sliderFeedbackCount += 1
                                            syncFieldsFromEnd()
                                        }
                                    }
                                ),
                                in: 0...max(1, totalDuration),
                                step: 1
                            )
                            .tint(palette.accent)
                        }
                    }
                }

                Section("精确时间输入") {
                    timeInputRow(
                        label: "开始",
                        hour: $startHourText,
                        minute: $startMinuteText,
                        second: $startSecondText,
                        onCommit: syncStartFromFields
                    )
                    timeInputRow(
                        label: "结束",
                        hour: $endHourText,
                        minute: $endMinuteText,
                        second: $endSecondText,
                        onCommit: syncEndFromFields
                    )
                }

                Section {
                    if let error = validationError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(palette.error)
                    } else {
                        Label(
                            "将下载 \(HomeFormatting.clock(startSeconds)) ～ \(HomeFormatting.clock(endSeconds))，共 \(HomeFormatting.clock(endSeconds - startSeconds))",
                            systemImage: "scissors"
                        )
                        .font(.subheadline.weight(.medium).monospacedDigit())
                        .foregroundStyle(palette.text)
                        .contentTransition(.numericText())
                        .animation(
                            Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                            value: "\(startSeconds)-\(endSeconds)"
                        )
                    }

                    Text("仅按需下载这一段，不重新编码、画质不变；开头会从最近关键帧对齐，可能略早几秒。")
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .sensoryFeedback(Motion.Feedback.selection, trigger: sliderFeedbackCount)
            .sensoryFeedback(Motion.Feedback.success, trigger: confirmFeedbackCount)
            .navigationTitle("只下一段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("下载这一段") {
                        isNumberFieldFocused = false
                        syncStartFromFields()
                        syncEndFromFields()
                        guard validationError == nil else { return }
                        confirmFeedbackCount += 1
                        onConfirm(TimeRangeSeconds(start: startSeconds, end: endSeconds))
                        dismiss()
                    }
                    .disabled(validationError != nil)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        isNumberFieldFocused = false
                    }
                }
            }
        }
    }

    private func timeInputRow(
        label: String,
        hour: Binding<String>,
        minute: Binding<String>,
        second: Binding<String>,
        onCommit: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(palette.textSecondary)
                .frame(width: 36, alignment: .leading)

            Spacer()

            if showsHoursField {
                numberBox(text: hour, unit: "时", onChange: onCommit)
            }
            numberBox(text: minute, unit: "分", onChange: onCommit)
            numberBox(text: second, unit: "秒", onChange: onCommit)
        }
    }

    private func numberBox(text: Binding<String>, unit: String, onChange: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            TextField("00", text: text)
                .keyboardType(.numberPad)
                .focused($isNumberFieldFocused)
                .multilineTextAlignment(.center)
                .font(.body.monospacedDigit())
                .frame(width: 44)
                .padding(.vertical, 6)
                .background(palette.subtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onChange(of: text.wrappedValue) { _, newValue in
                    let filtered = String(newValue.filter(\.isNumber).prefix(3))
                    if filtered != newValue {
                        text.wrappedValue = filtered
                    }
                    onChange()
                }

            Text(unit)
                .font(.caption)
                .foregroundStyle(palette.textTertiary)
        }
    }

    private func syncFieldsFromStart() {
        let parts = Self.split(seconds: Int(startSeconds), includeHours: showsHoursField)
        startHourText = parts.0
        startMinuteText = parts.1
        startSecondText = parts.2
    }

    private func syncFieldsFromEnd() {
        let parts = Self.split(seconds: Int(endSeconds), includeHours: showsHoursField)
        endHourText = parts.0
        endMinuteText = parts.1
        endSecondText = parts.2
    }

    private func syncStartFromFields() {
        let h = showsHoursField ? (Int(startHourText) ?? 0) : 0
        let m = Int(startMinuteText) ?? 0
        let s = Int(startSecondText) ?? 0
        startSeconds = Double(h * 3600 + m * 60 + s)
    }

    private func syncEndFromFields() {
        let h = showsHoursField ? (Int(endHourText) ?? 0) : 0
        let m = Int(endMinuteText) ?? 0
        let s = Int(endSecondText) ?? 0
        endSeconds = Double(h * 3600 + m * 60 + s)
    }

    private static func split(seconds: Int, includeHours: Bool) -> (String, String, String) {
        let clamped = max(0, seconds)
        let h = clamped / 3600
        let m = includeHours ? (clamped / 60) % 60 : (clamped / 60)
        let s = clamped % 60
        return (String(format: "%02d", h), String(format: "%02d", m), String(format: "%02d", s))
    }
}
