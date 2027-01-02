import CoreKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Native website & Bilibili login / cookie management screen (PLAN.md §10 / M8 / WO-07).
struct LoginView: View {
    var externalViewModel: LoginViewModel? = nil

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var localViewModel: LoginViewModel?
    @State private var isFileImporterPresented = false
    @State private var isClearAllConfirmPresented = false
    @State private var isBiliLogoutConfirmPresented = false
    @State private var feedbackTrigger = 0
    @State private var warningFeedbackTrigger = 0

    private var activeViewModel: LoginViewModel? {
        externalViewModel ?? localViewModel
    }

    var body: some View {
        NavigationStack {
            Group {
                if let vm = activeViewModel {
                    contentList(vm: vm)
                } else {
                    ProgressView("正在加载登录状态…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("网站登录与 Cookie")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if let vm = activeViewModel {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { await vm.reload() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(vm.isLoading)
                        .accessibilityLabel("刷新登录状态")
                    }
                }
            }
            .sensoryFeedback(Motion.Feedback.buttonTap, trigger: feedbackTrigger)
            .sensoryFeedback(Motion.Feedback.warning, trigger: warningFeedbackTrigger)
            .task(id: env.isEngineReady) {
                // Before the engine runs, every site would look signed out.
                guard activeViewModel == nil, env.isEngineReady else { return }
                let vm = LoginViewModel(authService: env.core.authService)
                localViewModel = vm
                await vm.reload()
            }
        }
    }

    @ViewBuilder
    private func contentList(vm: LoginViewModel) -> some View {
        @Bindable var bindableVM = vm

        List {
            if let status = vm.statusMessage, !status.isEmpty {
                Section {
                    Label(status, systemImage: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(palette.ok)
                }
            }

            if let error = vm.errorMessage, !error.isEmpty {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(palette.error)
                }
            }

            bilibiliSection(vm: vm)
            presetWebLoginSection(vm: vm)
            savedCookiesSection(vm: vm)

            Section("安全说明") {
                Label {
                    Text("所有网站与 B站登录凭据均使用系统钥匙串 AES-256-GCM 加密保存在本机，不会上传到任何服务器。")
                        .font(.footnote)
                        .foregroundStyle(palette.textTertiary)
                } icon: {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(palette.accent)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: vm.statusMessage)
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: vm.errorMessage)
        .refreshable {
            await vm.reload()
        }
        .sheet(isPresented: $bindableVM.isBiliQRPresented) {
            BiliQRLoginSheet(viewModel: vm)
                .presentationCornerRadius(24)
        }
        .sheet(item: $bindableVM.activeWebLoginSite) { preset in
            WebLoginSheet(
                preset: preset,
                clearExistingCookies: vm.clearExistingWebCookiesOnOpen,
                viewModel: vm
            )
            .presentationDetents([.large])
            .presentationContentInteraction(.scrolls)
            .presentationCornerRadius(24)
        }
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.plainText, .data],
            allowsMultipleSelection: false
        ) { result in
            handleCookieFileImport(result, vm: vm)
        }
        .confirmationDialog(
            "确定清除全部网站 Cookie 吗？",
            isPresented: $isClearAllConfirmPresented,
            titleVisibility: .visible
        ) {
            Button("清除全部", role: .destructive) {
                warningFeedbackTrigger += 1
                Task { await vm.clearCookiesAndUpdateStatus(site: nil) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除后需要重新登录或导入 cookies.txt。B站登录不受此操作影响。")
        }
        .confirmationDialog(
            "确定退出 B站账号吗？",
            isPresented: $isBiliLogoutConfirmPresented,
            titleVisibility: .visible
        ) {
            Button("退出登录", role: .destructive) {
                warningFeedbackTrigger += 1
                Task { await vm.logoutBili() }
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Bilibili Card Section

    @ViewBuilder
    private func bilibiliSection(vm: LoginViewModel) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(vm.biliAccount.loggedIn ? palette.tintAccent : palette.subtle)
                        .frame(width: 44, height: 44)
                        .overlay {
                            Image(systemName: vm.biliAccount.loggedIn ? "person.crop.circle.badge.checkmark" : "tv")
                                .font(.title3)
                                .foregroundStyle(vm.biliAccount.loggedIn ? palette.accent : palette.textTertiary)
                        }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(vm.biliAccount.loggedIn
                                 ? (vm.biliAccount.name.isEmpty ? "已登录 B站" : vm.biliAccount.name)
                                 : "未登录 B站")
                                .font(.headline)
                                .foregroundStyle(palette.text)

                            if vm.biliAccount.loggedIn && vm.biliAccount.isVIP {
                                Text(vm.biliAccount.vipLabel.isEmpty ? "大会员" : vm.biliAccount.vipLabel)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(palette.onAccent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(palette.brand, in: Capsule())
                            }
                        }

                        biliSubtitle(vm.biliAccount)
                    }

                    Spacer()
                }
            }
            .padding(.vertical, 4)

            Button {
                feedbackTrigger += 1
                vm.isBiliQRPresented = true
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(vm.biliAccount.loggedIn ? "重新电视端扫码登录" : "电视端扫码登录（推荐）")
                            .foregroundStyle(palette.text)
                        Text("长效约 180 天，可保存二维码后用 B站 App 相册扫一扫")
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                    }
                } icon: {
                    Image(systemName: "qrcode")
                        .foregroundStyle(palette.accent)
                }
            }

            Button {
                feedbackTrigger += 1
                vm.openWebLogin(
                    for: LoginViewModel.bilibiliWebPreset,
                    clearExistingCookies: vm.biliAccount.expired
                )
            } label: {
                Label {
                    Text("网页 / 短信登录 B站")
                        .foregroundStyle(palette.text)
                } icon: {
                    Image(systemName: "safari")
                        .foregroundStyle(palette.info)
                }
            }

            if vm.biliAccount.loggedIn {
                Button(role: .destructive) {
                    isBiliLogoutConfirmPresented = true
                } label: {
                    Label("退出 B站登录", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        } header: {
            Text("B站账号")
        }
    }

    @ViewBuilder
    private func biliSubtitle(_ account: BiliAccountStatus) -> some View {
        if account.expired {
            Text("登录已过期，请重新扫码或网页登录以恢复高画质")
                .font(.caption)
                .foregroundStyle(palette.error)
        } else if account.offline {
            Text("已保存登录信息（当前离线，暂未校验状态）")
                .font(.caption)
                .foregroundStyle(palette.warning)
        } else if account.loggedIn {
            Text(account.isVIP ? "可下载 4K / 1080P 高码率 / HDR / 杜比视界" : "已登录普通账号，可下载 1080P 与 AI 字幕")
                .font(.caption)
                .foregroundStyle(palette.ok)
        } else {
            Text("不登录最高 1080P；大会员登录后支持 4K / HDR / 无损音轨")
                .font(.caption)
                .foregroundStyle(palette.textTertiary)
        }
    }

    // MARK: - Preset Website Web Login Section

    @ViewBuilder
    private func presetWebLoginSection(vm: LoginViewModel) -> some View {
        @Bindable var bindableVM = vm

        Section {
            ForEach(vm.websitePresets) { preset in
                let saved = vm.cookieSites.first { $0.site == preset.site }
                let check = vm.loginCheckResults[preset.site]

                Button {
                    feedbackTrigger += 1
                    vm.openWebLogin(
                        for: preset,
                        clearExistingCookies: check?.state == .bad || (saved?.isExpired ?? false)
                    )
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.displayName)
                                .foregroundStyle(palette.text)
                            Text(preset.site)
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }

                        Spacer()

                        if let check {
                            loginStateBadge(check)
                        } else if let saved {
                            Text(saved.isExpired ? "可能已过期" : "\(saved.cookieCount) 条 Cookie")
                                .font(.caption)
                                .foregroundStyle(saved.isExpired ? palette.error : palette.textTertiary)
                        } else {
                            Text("网页登录")
                                .font(.caption)
                                .foregroundStyle(palette.accent)
                        }

                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.textQuaternary)
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("其它网站域名，如 vimeo.com", text: $bindableVM.customSiteInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit {
                        vm.openCustomWebLogin()
                    }
                Button("登录") {
                    feedbackTrigger += 1
                    vm.openCustomWebLogin()
                }
                .buttonStyle(.bordered)
                .disabled(vm.customSiteInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            Text("网站网页登录")
        } footer: {
            Text("YouTube 因谷歌限制不支持内嵌网页登录，请通过下方「导入 cookies.txt」导入。")
        }
    }

    // MARK: - Saved Cookies Management Section

    @ViewBuilder
    private func savedCookiesSection(vm: LoginViewModel) -> some View {
        Section {
            Button {
                feedbackTrigger += 1
                isFileImporterPresented = true
            } label: {
                Label("导入 cookies.txt 文件", systemImage: "doc.badge.plus")
            }

            Button {
                feedbackTrigger += 1
                Task { await vm.checkAllLogins(force: true) }
            } label: {
                HStack {
                    Label("一键检查所有登录有效性", systemImage: "checkmark.seal")
                    Spacer()
                    if vm.isCheckingLogins {
                        ProgressView()
                    }
                }
            }
            .disabled(vm.isCheckingLogins || vm.cookieSites.isEmpty)

            if vm.cookieSites.isEmpty {
                ContentUnavailableView("暂无已保存的网站 Cookie", systemImage: "key.slash")
                    .listRowBackground(Color.clear)
            } else {
                ForEach(vm.cookieSites) { site in
                    savedSiteRow(site: site, vm: vm)
                }

                Button(role: .destructive) {
                    isClearAllConfirmPresented = true
                } label: {
                    Label("清除全部网站 Cookie", systemImage: "trash")
                }
            }
        } header: {
            Text("已保存的网站登录（\(vm.cookieSites.count)）")
        }
    }

    @ViewBuilder
    private func savedSiteRow(site: CookieSiteStatus, vm: LoginViewModel) -> some View {
        let check = vm.loginCheckResults[site.site]
        let isTesting = vm.testingSite == site.site

        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(site.displayName)
                        .font(.body)
                        .foregroundStyle(palette.text)
                    if site.isExpired {
                        Text("已过期")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.error)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.error.opacity(0.14), in: Capsule())
                    }
                }
                Text("\(site.cookieCount) 条 Cookie · 已保存 \(site.ageDays) 天")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
            }

            Spacer()

            if isTesting {
                ProgressView()
            } else if let check {
                loginStateBadge(check)
            }

            Menu {
                Button {
                    Task { _ = await vm.testLogin(site: site.site) }
                } label: {
                    Label("测试有效性", systemImage: "checkmark.circle")
                }

                if let preset = WebLoginSitePreset.presets.first(where: { $0.site == site.site })
                    ?? LoginViewModel.customWebLoginPreset(from: site.site) {
                    Button {
                        vm.openWebLogin(for: preset, clearExistingCookies: true)
                    } label: {
                        Label("重新登录", systemImage: "safari")
                    }
                }

                Button(role: .destructive) {
                    Task { await vm.clearCookiesAndUpdateStatus(site: site.site) }
                } label: {
                    Label("清除此站点", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(palette.textSecondary)
            }
            .accessibilityLabel("\(site.displayName) 操作")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                Task { await vm.clearCookiesAndUpdateStatus(site: site.site) }
            } label: {
                Label("清除", systemImage: "trash")
            }
            Button {
                Task { _ = await vm.testLogin(site: site.site) }
            } label: {
                Label("测试", systemImage: "checkmark.circle")
            }
            .tint(palette.info)
        }
    }

    @ViewBuilder
    private func loginStateBadge(_ result: LoginCheckResult) -> some View {
        let color: Color = {
            switch result.state {
            case .ok: return palette.ok
            case .bad: return palette.error
            case .saved: return result.offline ? palette.warning : palette.textSecondary
            }
        }()
        Text(result.text.isEmpty ? (result.state == .ok ? "有效" : result.state == .bad ? "已失效" : "已保存") : result.text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.13), in: Capsule())
    }

    private func handleCookieFileImport(_ result: Result<[URL], Error>, vm: LoginViewModel) {
        switch result {
        case .failure(let error):
            vm.errorMessage = "选择文件失败：\(error.localizedDescription)"
        case .success(let urls):
            guard let pickedURL = urls.first else { return }
            Task {
                // Copy security-scoped file into temporary directory off main thread before handing to AuthService.
                let tempCopy: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                    let granted = pickedURL.startAccessingSecurityScopedResource()
                    defer {
                        if granted { pickedURL.stopAccessingSecurityScopedResource() }
                    }
                    let dst = FileManager.default.temporaryDirectory
                        .appendingPathComponent("import_\(UUID().uuidString)_\(pickedURL.lastPathComponent)")
                    do {
                        if FileManager.default.fileExists(atPath: dst.path) {
                            try FileManager.default.removeItem(at: dst)
                        }
                        try FileManager.default.copyItem(at: pickedURL, to: dst)
                        return .success(dst)
                    } catch {
                        return .failure(error)
                    }
                }.value

                switch tempCopy {
                case .success(let localURL):
                    await vm.importCookiesFile(at: localURL)
                    Task.detached(priority: .utility) {
                        try? FileManager.default.removeItem(at: localURL)
                    }
                case .failure(let error):
                    vm.errorMessage = "读取 cookies.txt 失败：\(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Bilibili TV QR Login Sheet

private struct BiliQRLoginSheet: View {
    let viewModel: LoginViewModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var qrImage: UIImage?
    @State private var refreshTask: Task<Void, Never>?
    @State private var savedPhotoFeedback = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    qrCard

                    statusLabel

                    HStack(spacing: 12) {
                        Button {
                            refreshTask?.cancel()
                            refreshTask = Task { await refreshQR() }
                        } label: {
                            Label("刷新二维码", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.isStartingBiliQR)

                        Button {
                            Task {
                                let saved = await viewModel.saveBiliQRToPhotos()
                                if saved { savedPhotoFeedback += 1 }
                            }
                        } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                        .disabled(qrImage == nil || viewModel.isSavingQRToPhotos)
                    }

                    if let status = viewModel.statusMessage, !status.isEmpty {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(palette.ok)
                            .multilineTextAlignment(.center)
                    }

                    if let error = viewModel.errorMessage, !error.isEmpty {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(palette.error)
                            .multilineTextAlignment(.center)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("使用步骤")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.text)
                        Text("1. 点「保存到相册」（或直接截屏）。\n2. 打开哔哩哔哩 App → 首页左上角「扫一扫」→ 右上角「相册」选这张二维码。\n3. 在 B站 App 里点「确认登录」，本页会自动完成登录。")
                            .font(.footnote)
                            .foregroundStyle(palette.textSecondary)
                        Text("这是电视端长效登录（约 180 天），B站 App 显示「登录云视听小电视」属正常现象。")
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(palette.subtle, in: RoundedRectangle(cornerRadius: 14))
                }
                .padding(20)
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("B站扫码登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        viewModel.stopBiliQRPolling()
                        dismiss()
                    }
                }
            }
            .sensoryFeedback(.success, trigger: savedPhotoFeedback)
            .onChange(of: viewModel.biliQRPollStatus?.state) { _, newState in
                if newState == .success {
                    viewModel.stopBiliQRPolling()
                    dismiss()
                }
            }
            .task {
                await refreshQR()
            }
            .onDisappear {
                refreshTask?.cancel()
                viewModel.stopBiliQRPolling()
            }
        }
    }

    private var qrCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20)
                .fill(Color.white)
                .overlay(
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(palette.border, lineWidth: 1)
                )

            if let qrImage {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(16)
                    .accessibilityLabel("B站登录二维码")
            } else if viewModel.isStartingBiliQR {
                VStack(spacing: 12) {
                    SparkMark(size: 40, busy: true)
                    Text("正在生成二维码…")
                        .font(.footnote)
                        .foregroundStyle(palette.textTertiary)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "qrcode")
                        .font(.system(size: 48))
                        .foregroundStyle(palette.textTertiary)
                    Text("点击下方「刷新二维码」重试")
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                }
            }
        }
        .frame(width: 248, height: 248)
    }

    private var statusLabel: some View {
        let poll = viewModel.biliQRPollStatus
        let text: String = {
            if let message = poll?.message, !message.isEmpty { return message }
            switch poll?.state {
            case .waiting: return "等待扫码…"
            case .scanned: return "已扫码，请在 B站 App 里点「确认登录」"
            case .expired: return "二维码已过期，请点「刷新二维码」"
            case .success: return "登录成功"
            case .error: return "扫码状态异常，请刷新重试"
            case .none: return "正在准备二维码…"
            }
        }()
        let color: Color = {
            switch poll?.state {
            case .scanned: return palette.info
            case .expired, .error: return palette.error
            case .success: return palette.ok
            case .waiting, .none: return palette.text
            }
        }()

        return HStack(spacing: 6) {
            if viewModel.isBiliQRPolling && (poll?.state == .waiting || poll?.state == .scanned) {
                ProgressView()
                    .controlSize(.small)
            }
            Text(text)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(color)
        }
        .animation(Motion.resolve(Motion.toastSpring, reduceMotion: reduceMotion), value: text)
    }

    private func refreshQR() async {
        viewModel.stopBiliQRPolling()
        qrImage = nil
        await viewModel.startBiliQRWithTempFile()
        if let url = viewModel.biliQRImageURL {
            let loaded = await Task.detached(priority: .userInitiated) {
                guard let data = try? Data(contentsOf: url) else { return nil as UIImage? }
                return UIImage(data: data)
            }.value
            qrImage = loaded
        }
        if !Task.isCancelled, viewModel.biliQRPollStatus?.state == .waiting {
            viewModel.startBiliQRPolling()
        }
    }
}

#Preview {
    LoginView()
        .environment(AppEnvironment.preview)
}
