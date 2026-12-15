import PanKit
import SwiftUI

/// Native sheet for managing Baidu / Quark / 123 / Mega / PikPak accounts, QR code polling, and PikPak browser auth.
struct PanAccountsSheet: View {
    @Bindable var viewModel: PanViewModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.palette) private var palette
    @Environment(AppRouter.self) private var router

    @State private var pollTask: Task<Void, Never>?
    @State private var pikpakTokenDraft: String = ""
    @State private var isTokenEntryExpanded: Bool = false
    @State private var pendingLogoutProvider: PanProvider?
    @State private var isStartingLogin: Bool = false
    @State private var isSavingQRToPhotos: Bool = false
    @State private var savedPhotoFeedback: Int = 0

    var body: some View {
        NavigationStack {
            List {
                if let active = viewModel.activeQRLogin {
                    activeLoginSection(provider: active.provider, qr: active.qr)
                }

                Section {
                    if viewModel.accounts.isEmpty && viewModel.isRefreshingAccounts {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在读取网盘账号状态…")
                                .foregroundStyle(palette.textSecondary)
                        }
                        .listRowBackground(palette.surface)
                    } else {
                        ForEach(viewModel.accounts) { account in
                            accountRow(account)
                                .listRowBackground(palette.surface)
                        }
                    }
                } header: {
                    Text("网盘账号")
                } footer: {
                    Text("百度、夸克、123云盘支持 App 扫码登录；PikPak 支持浏览器授权；Mega 分享无需登录。")
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("网盘账号管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await viewModel.refreshAccounts(force: true) }
                    } label: {
                        if viewModel.isRefreshingAccounts {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(viewModel.isRefreshingAccounts)
                    .accessibilityLabel("刷新账号状态")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        stopPolling()
                        viewModel.cancelQRLogin()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .task {
                if viewModel.accounts.isEmpty {
                    await viewModel.refreshAccounts()
                }
            }
            .onDisappear {
                stopPolling()
            }
            .sensoryFeedback(.success, trigger: savedPhotoFeedback)
            .confirmationDialog(
                "退出 \(pendingLogoutProvider?.displayName ?? "") 登录？",
                isPresented: Binding(
                    get: { pendingLogoutProvider != nil },
                    set: { if !$0 { pendingLogoutProvider = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("退出登录", role: .destructive) {
                    guard let provider = pendingLogoutProvider else { return }
                    pendingLogoutProvider = nil
                    Task {
                        do {
                            try await viewModel.logout(provider: provider)
                            router.showToast("已退出 \(provider.displayName)")
                        } catch {
                            router.showToast("退出失败：\(error.localizedDescription)")
                        }
                    }
                }
                Button("取消", role: .cancel) { pendingLogoutProvider = nil }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(24)
    }

    private func accountRow(_ account: PanAccount) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(account.providerName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.text)

                    statusBadge(for: account)

                    if account.isVIP && !account.vipLabel.isEmpty {
                        Text(account.vipLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.brand)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.tintAccent, in: Capsule())
                    }
                }

                if account.loggedIn && !account.nickname.isEmpty {
                    Text(account.nickname)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                } else if !account.note.isEmpty {
                    Text(account.note)
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                }
            }

            Spacer(minLength: 8)

            if account.canLogin {
                if account.loggedIn && !account.expired {
                    Button("退出", role: .destructive) {
                        pendingLogoutProvider = account.provider
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(account.expired ? "重新登录" : (PanViewModel.browserAuthProviders.contains(account.provider) ? "浏览器授权" : "扫码登录")) {
                        beginLogin(for: account.provider)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isStartingLogin)
                }
            } else {
                Text("免登录")
                    .font(.caption)
                    .foregroundStyle(palette.textQuaternary)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func statusBadge(for account: PanAccount) -> some View {
        if !account.canLogin {
            EmptyView()
        } else if account.expired {
            Text("已过期")
                .font(.caption2.weight(.medium))
                .foregroundStyle(palette.warning)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(palette.warning.opacity(0.14), in: Capsule())
        } else if account.loggedIn {
            Text("已登录")
                .font(.caption2.weight(.medium))
                .foregroundStyle(palette.ok)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(palette.ok.opacity(0.14), in: Capsule())
        } else {
            Text("未登录")
                .font(.caption2)
                .foregroundStyle(palette.textTertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(palette.subtle, in: Capsule())
        }
    }

    private func activeLoginSection(provider: PanProvider, qr: PanQRLogin) -> some View {
        let isBrowserAuth = PanViewModel.browserAuthProviders.contains(provider)

        return Section(isBrowserAuth ? "登录 \(provider.displayName)" : "扫码登录\(provider.displayName)") {
            VStack(spacing: 14) {
                if isBrowserAuth {
                    browserAuthView(provider: provider, qr: qr)
                } else {
                    qrCodeView(provider: provider, qr: qr)
                }

                HStack(spacing: 8) {
                    if !viewModel.isActiveQRExpired {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(viewModel.activeQRStatusMessage.isEmpty ? qr.hint : viewModel.activeQRStatusMessage)
                        .font(.caption)
                        .foregroundStyle(viewModel.isActiveQRExpired ? palette.warning : palette.textSecondary)
                        .multilineTextAlignment(.center)
                }

                if !isBrowserAuth {
                    Text("单台手机可先保存到相册，再在 \(provider.displayName) App「扫一扫 → 相册」中选图登录。")
                        .font(.caption2)
                        .foregroundStyle(palette.textTertiary)
                        .multilineTextAlignment(.center)
                }

                HStack(spacing: 12) {
                    if !isBrowserAuth {
                        Button {
                            saveQRToPhotos(qr.imageDataURI, provider: provider)
                        } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                        .controlSize(.small)
                        .disabled(isSavingQRToPhotos || DataURIImageDecoder.decode(qr.imageDataURI) == nil)
                    }

                    if viewModel.isActiveQRExpired {
                        Button("刷新二维码") {
                            beginLogin(for: provider)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    Button("取消登录") {
                        stopPolling()
                        viewModel.cancelQRLogin()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .listRowBackground(palette.surface)
        }
    }

    @ViewBuilder
    private func qrCodeView(provider: PanProvider, qr: PanQRLogin) -> some View {
        DataURIImageView(dataURI: qr.imageDataURI) { image in
            image
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: 200, height: 200)
                .padding(10)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(palette.border, lineWidth: 1)
                )
        } placeholder: {
            VStack(spacing: 8) {
                Image(systemName: "qrcode")
                    .font(.system(size: 56))
                    .foregroundStyle(palette.textTertiary)
                Text("二维码由网盘引擎生成")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
            }
            .frame(width: 190, height: 190)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func browserAuthView(provider: PanProvider, qr: PanQRLogin) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "safari")
                .font(.system(size: 40))
                .foregroundStyle(palette.accent)

            Text("PikPak 需在系统浏览器中完成账号授权，授权成功后返回此页自动生效。")
                .font(.footnote)
                .foregroundStyle(palette.textSecondary)
                .multilineTextAlignment(.center)

            if let raw = qr.browserLink, let url = URL(string: raw) {
                Button {
                    openURL(url)
                } label: {
                    Label("打开浏览器授权", systemImage: "arrow.up.right.square")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }

            if let fallback = qr.fallbackLink, let url = URL(string: fallback) {
                Button("备用授权链接") {
                    openURL(url)
                }
                .font(.caption)
            }

            DisclosureGroup("手动粘贴授权 Token", isExpanded: $isTokenEntryExpanded) {
                HStack(spacing: 8) {
                    TextField("粘贴 PikPak Token", text: $pikpakTokenDraft)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("提交") {
                        let token = pikpakTokenDraft
                        Task {
                            do {
                                _ = try await viewModel.loginWithToken(provider: provider, token: token)
                                pikpakTokenDraft = ""
                                stopPolling()
                                router.showToast("已登录 \(provider.displayName)")
                            } catch {
                                router.showToast("授权失败：\(error.localizedDescription)")
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pikpakTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.top, 6)
            }
            .font(.caption)
            .foregroundStyle(palette.textSecondary)
        }
    }

    private func beginLogin(for provider: PanProvider) {
        stopPolling()
        isStartingLogin = true
        Task {
            defer { isStartingLogin = false }
            do {
                try await viewModel.startQRLogin(provider: provider)
                startPolling()
            } catch {
                router.showToast("启动登录失败：\(error.localizedDescription)")
            }
        }
    }

    private func startPolling() {
        stopPolling()
        pollTask = Task {
            while !Task.isCancelled && viewModel.activeQRLogin != nil {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { break }
                do {
                    if let res = try await viewModel.pollQRLogin() {
                        if res.status == .confirmed {
                            router.showToast("网盘账号登录成功")
                            break
                        } else if res.status == .expired || res.status == .error {
                            break
                        }
                    }
                } catch {
                    break
                }
            }
        }
    }

    private func saveQRToPhotos(_ dataURI: String, provider: PanProvider) {
        isSavingQRToPhotos = true
        Task {
            defer { isSavingQRToPhotos = false }
            switch await QRPhotoSaver.saveDataURI(dataURI) {
            case .success:
                savedPhotoFeedback += 1
                router.showToast("二维码已保存到相册，可打开 \(provider.displayName) App「扫一扫 → 相册」登录")
            case .failure(let error):
                router.showToast(error.localizedDescription)
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }
}
