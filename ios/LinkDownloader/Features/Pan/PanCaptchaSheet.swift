import PanKit
import SwiftUI

/// Native sheet presented when `PanEngineEvent.captchaAsked` requires user verification.
struct PanCaptchaSheet: View {
    let challenge: PanCaptchaChallenge
    let isRefreshing: Bool
    let onSubmit: @MainActor (String) async throws -> Void
    let onRefresh: @MainActor () async throws -> Void
    let onCancel: @MainActor () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(AppRouter.self) private var router

    @State private var codeInput: String = ""
    @State private var isSubmitting: Bool = false
    @State private var submitFeedbackCount: Int = 0
    @State private var warningFeedbackCount: Int = 0

    init(
        challenge: PanCaptchaChallenge,
        isRefreshing: Bool,
        onSubmit: @escaping @MainActor (String) async throws -> Void,
        onRefresh: @escaping @MainActor () async throws -> Void,
        onCancel: @escaping @MainActor () async throws -> Void
    ) {
        self.challenge = challenge
        self.isRefreshing = isRefreshing
        self.onSubmit = onSubmit
        self.onRefresh = onRefresh
        self.onCancel = onCancel
    }

    @MainActor
    init(challenge: PanCaptchaChallenge, viewModel: PanViewModel) {
        self.init(
            challenge: challenge,
            isRefreshing: viewModel.isRefreshingCaptcha,
            onSubmit: { code in try await viewModel.submitCaptcha(code: code) },
            onRefresh: { try await viewModel.refreshCaptcha() },
            onCancel: { try await viewModel.cancelCaptcha() }
        )
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Text(challenge.prompt.isEmpty ? "请输入下方验证码以继续\(challenge.provider.displayName)操作" : challenge.prompt)
                    .font(.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)

                captchaImageView

                HStack(spacing: 10) {
                    TextField("输入图形验证码", text: $codeInput)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { submit() }

                    Button {
                        refresh()
                    } label: {
                        if isRefreshing {
                            ProgressView()
                                .frame(width: 24, height: 24)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .frame(width: 24, height: 24)
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isRefreshing || isSubmitting)
                    .accessibilityLabel("刷新验证码")
                }

                Button {
                    submit()
                } label: {
                    HStack {
                        if isSubmitting {
                            ProgressView()
                                .tint(palette.onPrimary)
                        }
                        Text("提交验证")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .disabled(codeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)

                Spacer()
            }
            .padding(20)
            .background(palette.background.ignoresSafeArea())
            .sensoryFeedback(Motion.Feedback.buttonTap, trigger: submitFeedbackCount)
            .sensoryFeedback(Motion.Feedback.warning, trigger: warningFeedbackCount)
            .navigationTitle("安全验证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        cancel()
                    }
                    .disabled(isSubmitting)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(24)
        .interactiveDismissDisabled(isSubmitting)
    }

    @ViewBuilder
    private var captchaImageView: some View {
        DataURIImageView(dataURI: challenge.imageDataURI) { image in
            image
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 260, maxHeight: 110)
                .padding(8)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(palette.border, lineWidth: 1)
                )
        } placeholder: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield")
                    .font(.title2)
                    .foregroundStyle(palette.accent)
                Text("验证码图片加载中")
                    .font(.footnote)
                    .foregroundStyle(palette.textTertiary)
            }
            .frame(maxWidth: 260, minHeight: 88)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func submit() {
        let code = codeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, !isSubmitting else { return }
        submitFeedbackCount += 1
        isSubmitting = true
        Task {
            defer { isSubmitting = false }
            do {
                try await onSubmit(code)
                codeInput = ""
            } catch {
                warningFeedbackCount += 1
                router.showToast("验证码提交失败：\(error.localizedDescription)")
            }
        }
    }

    private func refresh() {
        submitFeedbackCount += 1
        Task {
            do {
                codeInput = ""
                try await onRefresh()
            } catch {
                warningFeedbackCount += 1
                router.showToast("刷新验证码失败：\(error.localizedDescription)")
            }
        }
    }

    private func cancel() {
        warningFeedbackCount += 1
        Task {
            _ = try? await onCancel()
            dismiss()
        }
    }
}
