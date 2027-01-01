import PanKit
import SwiftUI
import UIKit

/// Native sheet guiding Telegram API credentials (`api_id`/`api_hash`), QR code login + polling,
/// and phone number + verification code + 2FA password login.
struct TelegramLoginSheet: View {
    enum LoginTab: String, CaseIterable, Identifiable {
        case qr = "扫码登录"
        case phone = "手机号登录"
        case api = "API 凭据"

        var id: String { rawValue }
    }

    @Bindable var viewModel: TelegramViewModel
    let initialTab: LoginTab
    let onLoggedIn: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(AppRouter.self) private var router

    @State private var selectedTab: LoginTab
    @State private var apiIDInput: String = ""
    @State private var apiHashInput: String = ""
    @State private var phoneInput: String = ""
    @State private var codeInput: String = ""
    @State private var passwordInput: String = ""
    @State private var isBusy: Bool = false
    @State private var isSavingQRToPhotos: Bool = false
    @State private var savedPhotoFeedback: Int = 0
    @State private var localError: String?
    @State private var qrPollTask: Task<Void, Never>?
    @State private var submitFeedbackCount: Int = 0
    @State private var warningFeedbackCount: Int = 0
    @FocusState private var isNumericKeyboardFocused: Bool

    static func defaultLoginTab(
        hasAPI: Bool,
        idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom
    ) -> LoginTab {
        guard hasAPI else { return .api }
        return idiom == .phone ? .phone : .qr
    }

    init(
        viewModel: TelegramViewModel,
        initialTab: LoginTab? = nil,
        onLoggedIn: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        let resolvedTab = initialTab ?? Self.defaultLoginTab(hasAPI: viewModel.status.hasAPI)
        self.initialTab = resolvedTab
        self.onLoggedIn = onLoggedIn
        _selectedTab = State(initialValue: resolvedTab)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("登录方式", selection: $selectedTab) {
                        ForEach(LoginTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                if let localError, !localError.isEmpty {
                    Section {
                        Label(localError, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(palette.error)
                    }
                }

                switch selectedTab {
                case .api:
                    apiCredentialsSections
                case .qr:
                    qrLoginSections
                case .phone:
                    phoneLoginSections
                }
            }
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .sensoryFeedback(Motion.Feedback.buttonTap, trigger: submitFeedbackCount)
            .sensoryFeedback(Motion.Feedback.warning, trigger: warningFeedbackCount)
            .navigationTitle("登录 Telegram")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        isNumericKeyboardFocused = false
                        stopQRPolling()
                        Task { await viewModel.cancelLogin() }
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        isNumericKeyboardFocused = false
                    }
                }
            }
            .onAppear {
                if viewModel.status.apiID > 0 {
                    apiIDInput = String(viewModel.status.apiID)
                }
                if selectedTab == .qr && viewModel.status.hasAPI {
                    startQRFlow()
                }
            }
            .onChange(of: selectedTab) { _, newTab in
                localError = nil
                stopQRPolling()
                if newTab == .qr && viewModel.status.hasAPI {
                    startQRFlow()
                }
            }
            .onDisappear {
                stopQRPolling()
            }
            .sensoryFeedback(.success, trigger: savedPhotoFeedback)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(24)
    }

    // MARK: - API Credentials Tab

    @ViewBuilder
    private var apiCredentialsSections: some View {
        Section {
            TextField("API ID（纯数字）", text: $apiIDInput)
                .keyboardType(.numberPad)
                .focused($isNumericKeyboardFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            SecureField("API Hash（32 位十六进制）", text: $apiHashInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            Button {
                saveAPI()
            } label: {
                HStack {
                    if isBusy { ProgressView() }
                    Text("保存 API 凭据")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
            }
            .disabled(isBusy || apiIDInput.trimmingCharacters(in: .whitespaces).isEmpty || apiHashInput.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("自定义 Telegram API 凭据")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("自编译版本不含内置 Telegram API 凭据。请登录 my.telegram.org 创建应用后填入 api_id 和 api_hash，凭据仅保存在本机。")
                if let portalURL = URL(string: "https://my.telegram.org/apps") {
                    Link("打开 my.telegram.org/apps", destination: portalURL)
                        .font(.footnote)
                }
            }
        }
    }

    // MARK: - QR Login Tab

    @ViewBuilder
    private var qrLoginSections: some View {
        if !viewModel.status.hasAPI {
            missingAPISection
        } else if viewModel.loginState?.stage == "password" {
            twoFactorPasswordSection
        } else {
            Section {
                VStack(spacing: 14) {
                    DataURIImageView(dataURI: viewModel.loginState?.qrImageDataURI) { image in
                        image
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 210, height: 210)
                            .padding(10)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.border, lineWidth: 1))
                    } placeholder: {
                        VStack(spacing: 10) {
                            if isBusy {
                                ProgressView()
                            } else {
                                Image(systemName: "qrcode")
                                    .font(.system(size: 56))
                                    .foregroundStyle(palette.textTertiary)
                            }
                            Text(isBusy ? "正在连接 Telegram 生成二维码…" : "点击下方按钮获取扫码登录二维码")
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }
                        .frame(width: 200, height: 200)
                        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
                    }

                    Text("在另一台设备打开 Telegram → 设置 → 设备 → 关联桌面设备扫描此二维码，或先保存到相册。")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .multilineTextAlignment(.center)

                    HStack(spacing: 12) {
                        Button("刷新二维码") {
                            startQRFlow()
                        }
                        .buttonStyle(.bordered)
                        .disabled(isBusy)

                        Button {
                            saveQRToPhotos()
                        } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                        .disabled(
                            isBusy
                            || isSavingQRToPhotos
                            || DataURIImageDecoder.decode(viewModel.loginState?.qrImageDataURI ?? "") == nil
                        )
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
        }
    }

    // MARK: - Phone + Code + 2FA Password Tab

    @ViewBuilder
    private var phoneLoginSections: some View {
        if !viewModel.status.hasAPI {
            missingAPISection
        } else if viewModel.loginState?.stage == "password" {
            twoFactorPasswordSection
        } else {
            Section("1. 输入手机号（含国际区号）") {
                Label(
                    "验证码会发到已登录的 Telegram App 内（不是短信），请切到 Telegram 官方消息查看。",
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(palette.textSecondary)

                TextField("例如 +86 13800138000", text: $phoneInput)
                    .keyboardType(.phonePad)
                    .focused($isNumericKeyboardFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button {
                    sendPhoneCode()
                } label: {
                    HStack {
                        if isBusy { ProgressView() }
                        Text(viewModel.loginState?.stage == "code" ? "重新发送验证码" : "发送验证码")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(isBusy || phoneInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if viewModel.loginState?.stage == "code" {
                Section {
                    TextField("输入 Telegram 收到的验证码", text: $codeInput)
                        .keyboardType(.numberPad)
                        .focused($isNumericKeyboardFocused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        submitVerificationCode()
                    } label: {
                        HStack {
                            if isBusy { ProgressView() }
                            Text("验证并登录")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(isBusy || codeInput.trimmingCharacters(in: .whitespaces).isEmpty)

                    Button("换一种方式重发验证码") {
                        resendVerificationCode()
                    }
                    .font(.footnote)
                    .disabled(isBusy)
                } header: {
                    Text("2. 验证码")
                } footer: {
                    if let hint = viewModel.loginState?.phoneHint, !hint.isEmpty {
                        Text("验证码已发送至 \(hint)，请留意 Telegram 客户端内的官方登录通知。")
                    }
                }
            }
        }
    }

    private var twoFactorPasswordSection: some View {
        Section {
            SecureField("两步验证密码", text: $passwordInput)
                .submitLabel(.done)
                .onSubmit { submit2FAPassword() }

            Button {
                submit2FAPassword()
            } label: {
                HStack {
                    if isBusy { ProgressView() }
                    Text("验证两步密码并登录")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
            }
            .disabled(isBusy || passwordInput.isEmpty)
        } header: {
            Text("两步验证密码")
        } footer: {
            if let hint = viewModel.loginState?.passwordHint, !hint.isEmpty {
                Text("密码提示：\(hint)")
            } else {
                Text("你的账号开启了两步验证，请输入云端密码完成登录。")
            }
        }
    }

    private var missingAPISection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Label("尚未配置 API 凭据", systemImage: "key.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.warning)
                Text("请先在「API 凭据」页签填入 api_id 和 api_hash，然后再扫码或用手机号登录。")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                Button("去配置 API 凭据") {
                    selectedTab = .api
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.vertical, 6)
        }
    }

    // MARK: - Actions

    private func saveAPI() {
        localError = nil
        let trimmedID = apiIDInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let numericID = Int(trimmedID), numericID > 0 else {
            localError = "API ID 必须是大于 0 的数字"
            warningFeedbackCount += 1
            return
        }
        let hash = apiHashInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hash.isEmpty else {
            localError = "请输入有效的 API Hash"
            warningFeedbackCount += 1
            return
        }

        submitFeedbackCount += 1
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                try await viewModel.saveAPICredentials(apiID: numericID, apiHash: hash)
                router.showToast("已保存 Telegram API 凭据")
                if viewModel.status.hasAPI {
                    selectedTab = Self.defaultLoginTab(hasAPI: true)
                }
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func startQRFlow() {
        stopQRPolling()
        localError = nil
        isBusy = true
        qrPollTask = Task { // one task from fetching the code to the last check, so that closing the sheet stops it all
            do {
                defer { isBusy = false }
                try await viewModel.startQRLogin()
            } catch {
                if !Task.isCancelled { localError = "获取二维码失败：\(error.localizedDescription)" }
                return
            }
            var failures = 0
            while !Task.isCancelled && !viewModel.status.loggedIn && failures < maxFailedLoginChecks {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { break }
                do {
                    let state = try await viewModel.pollLoginState()
                    failures = 0
                    if viewModel.status.loggedIn || state.stage == "done" {
                        router.showToast("已登录 Telegram")
                        onLoggedIn()
                        dismiss()
                        break
                    }
                    if state.stage == "password" {
                        break
                    }
                    if state.stage == "error" && !state.errorMessage.isEmpty {
                        localError = state.errorMessage
                        break
                    }
                } catch {
                    failures += 1
                }
            }
        }
    }

    private func saveQRToPhotos() {
        guard let uri = viewModel.loginState?.qrImageDataURI, !uri.isEmpty else { return }
        isSavingQRToPhotos = true
        Task {
            defer { isSavingQRToPhotos = false }
            switch await QRPhotoSaver.saveDataURI(uri) {
            case .success:
                savedPhotoFeedback += 1
                router.showToast("二维码已保存到相册")
            case .failure(let error):
                router.showToast(error.localizedDescription)
            }
        }
    }

    private func stopQRPolling() {
        qrPollTask?.cancel()
        qrPollTask = nil
    }

    private func sendPhoneCode() {
        localError = nil
        submitFeedbackCount += 1
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                try await viewModel.sendPhoneCode(phone: phoneInput)
                router.showToast("验证码已发送")
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func resendVerificationCode() {
        localError = nil
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                try await viewModel.resendCode()
                router.showToast("已重新发送验证码")
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func submitVerificationCode() {
        localError = nil
        submitFeedbackCount += 1
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                try await viewModel.submitCode(codeInput)
                if viewModel.status.loggedIn {
                    router.showToast("已登录 Telegram")
                    onLoggedIn()
                    dismiss()
                }
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func submit2FAPassword() {
        localError = nil
        submitFeedbackCount += 1
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                try await viewModel.submitPassword(passwordInput)
                if viewModel.status.loggedIn {
                    router.showToast("已登录 Telegram")
                    onLoggedIn()
                    dismiss()
                }
            } catch {
                localError = error.localizedDescription
            }
        }
    }
}
