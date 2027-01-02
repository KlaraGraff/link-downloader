import PanKit
import SwiftUI

/// Telegram channel & dialog browser with API credentials / QR / phone login onboarding.
struct TelegramView: View {
    let showsMenuButton: Bool
    var externalViewModel: TelegramViewModel? = nil

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var localViewModel: TelegramViewModel?
    @State private var isLoginSheetPresented: Bool = false
    @State private var requestedLoginTab: TelegramLoginSheet.LoginTab?
    @State private var isLogoutConfirmPresented: Bool = false
    @State private var feedbackTrigger: Int = 0

    private var viewModel: TelegramViewModel? {
        externalViewModel ?? localViewModel
    }

    var body: some View {
        Group {
            if let vm = viewModel, vm.hasStatus {
                if vm.status.loggedIn {
                    loggedInContent(vm)
                } else {
                    loggedOutOnboarding(vm)
                }
            } else if let vm = viewModel, env.isEngineReady, let error = vm.errorMessage {
                ContentUnavailableView {
                    Label("读取 Telegram 登录状态失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("重试") {
                        Task { await load(vm) }
                    }
                    .buttonStyle(.bordered)
                }
                .background(palette.background.ignoresSafeArea())
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.background.ignoresSafeArea())
            }
        }
        .navigationTitle("Telegram")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if showsMenuButton {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                            router.isSidebarOpen = true
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal")
                            .foregroundStyle(palette.text)
                    }
                    .accessibilityLabel("打开侧边栏")
                }
            }

            if let vm = viewModel, vm.hasStatus {
                ToolbarItem(placement: .topBarTrailing) {
                    if vm.status.loggedIn {
                        Menu {
                            Button {
                                Task { try? await vm.loadDialogs() }
                            } label: {
                                Label("刷新我的对话", systemImage: "arrow.clockwise")
                            }

                            Button {
                                requestedLoginTab = .api
                                isLoginSheetPresented = true
                            } label: {
                                Label("API 凭据设置", systemImage: "key")
                            }

                            Divider()

                            Button(role: .destructive) {
                                isLogoutConfirmPresented = true
                            } label: {
                                Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                            }
                        } label: {
                            Image(systemName: "person.crop.circle.badge.checkmark")
                                .foregroundStyle(palette.accent)
                        }
                        .accessibilityLabel("Telegram 账号选项")
                    } else {
                        Button("登录") {
                            requestedLoginTab = vm.status.hasAPI ? .qr : .api
                            isLoginSheetPresented = true
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $isLoginSheetPresented) {
            if let vm = viewModel {
                TelegramLoginSheet(viewModel: vm, initialTab: requestedLoginTab) {
                    Task {
                        try? await vm.loadDialogs()
                        await consumePendingLinkIfNeeded()
                    }
                }
            }
        }
        .confirmationDialog(
            "退出 Telegram 登录？",
            isPresented: $isLogoutConfirmPresented,
            titleVisibility: .visible
        ) {
            Button("退出登录", role: .destructive) {
                guard let vm = viewModel else { return }
                Task {
                    do {
                        try await vm.logout()
                        router.showToast("已退出 Telegram 登录")
                    } catch {
                        router.showToast("退出失败：\(error.localizedDescription)")
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sensoryFeedback(Motion.Feedback.buttonTap, trigger: feedbackTrigger)
        .task(id: env.isEngineReady) {
            let vm: TelegramViewModel
            if let existing = viewModel {
                vm = existing
            } else {
                let created = TelegramViewModel(panEngine: env.panEngine)
                localViewModel = created
                vm = created
            }
            vm.startEventListener()
            guard env.isEngineReady else { return }
            await load(vm)
        }
        .onDisappear {
            if case .telegramChannel = router.path.last {
                return
            }
            viewModel?.stopEventListener()
        }
        .onChange(of: router.pendingInputText) { _, _ in
            Task { await consumePendingLinkIfNeeded() }
        }
    }

    // MARK: - Logged Out Onboarding

    private func loggedOutOnboarding(_ vm: TelegramViewModel) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(palette.tintAccent)
                            .frame(width: 72, height: 72)
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(palette.accent)
                    }

                    Text("Telegram 频道与对话下载")
                        .font(AppTypography.brandTitle)
                        .foregroundStyle(palette.text)

                    Text("登录后可浏览「我的对话」与收藏夹，按视频、音频、语音、文件分类扫描频道媒体并批量加入下载队列。")
                        .font(.subheadline)
                        .foregroundStyle(palette.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 24)

                VStack(alignment: .leading, spacing: 12) {
                    onboardingStepRow(
                        number: "1",
                        title: "配置 API 凭据",
                        subtitle: vm.status.hasAPI ? "已配置（API ID: \(vm.status.apiID)）" : "填入你自己的 api_id 与 api_hash",
                        isDone: vm.status.hasAPI
                    )
                    Divider().overlay(palette.border)
                    onboardingStepRow(
                        number: "2",
                        title: "扫码或手机号登录",
                        subtitle: "支持桌面设备扫码、短信/客户端验证码与两步验证密码",
                        isDone: false
                    )
                }
                .padding(16)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(palette.border, lineWidth: 1))

                VStack(spacing: 10) {
                    Button {
                        requestedLoginTab = vm.status.hasAPI ? .qr : .api
                        isLoginSheetPresented = true
                    } label: {
                        Label(
                            vm.status.hasAPI ? "立即登录 Telegram" : "配置 API 凭据并登录",
                            systemImage: vm.status.hasAPI ? "qrcode" : "key.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .foregroundStyle(palette.onPrimary)
                        .background(palette.primary, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(ClaudePressButtonStyle())

                    if vm.status.hasAPI {
                        HStack(spacing: 12) {
                            Button("手机号登录") {
                                requestedLoginTab = .phone
                                isLoginSheetPresented = true
                            }
                            .buttonStyle(.bordered)

                            Button("修改 API 凭据") {
                                requestedLoginTab = .api
                                isLoginSheetPresented = true
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
            .padding(20)
        }
        .background(palette.background.ignoresSafeArea())
    }

    private func onboardingStepRow(number: String, title: String, subtitle: String, isDone: Bool) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(isDone ? palette.ok.opacity(0.16) : palette.subtle)
                    .frame(width: 28, height: 28)
                if isDone {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(palette.ok)
                } else {
                    Text(number)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.text)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
            }
        }
    }

    // MARK: - Logged In Content

    @ViewBuilder
    private func loggedInContent(_ vm: TelegramViewModel) -> some View {
        @Bindable var bindableVM = vm

        List {
            // Link input bar
            Section {
                VStack(spacing: 10) {
                    TextField("粘贴 t.me 频道/群组/消息链接或 tg://saved…", text: $bindableVM.linkInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit {
                            openFromLinkInput(vm)
                        }

                    HStack(spacing: 10) {
                        PasteButton(payloadType: String.self) { items in
                            guard let pasted = items.first, !pasted.isEmpty else { return }
                            vm.linkInput = pasted
                            openFromLinkInput(vm)
                        }
                        .buttonBorderShape(.capsule)
                        .tint(palette.accent)

                        Spacer()

                        Button {
                            openFromLinkInput(vm)
                        } label: {
                            Label("打开频道", systemImage: "arrow.right.circle.fill")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .disabled(vm.linkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || vm.isLoading)
                    }
                }
                .padding(.vertical, 4)
                .listRowBackground(palette.surface)
            } header: {
                if let user = vm.status.user {
                    Text("已登录：\(user.displayName)")
                        .font(AppTypography.sectionHeader)
                }
            }

            if let error = vm.errorMessage {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(palette.error)
                        .listRowBackground(palette.surface)
                }
            }

            // My dialogs list (including Saved Messages `tg://saved`)
            Section("我的对话") {
                if vm.isLoading && vm.dialogs.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在加载对话列表…")
                            .foregroundStyle(palette.textSecondary)
                    }
                    .listRowBackground(palette.surface)
                } else if vm.filteredDialogs.isEmpty {
                    if vm.dialogSearchQuery.isEmpty {
                        ContentUnavailableView {
                            Label("暂无对话", systemImage: "paperplane")
                        } description: {
                            Text("可在上方直接输入 t.me 链接打开频道")
                        }
                        .listRowBackground(Color.clear)
                    } else {
                        ContentUnavailableView.search(text: vm.dialogSearchQuery)
                            .listRowBackground(Color.clear)
                    }
                } else {
                    ForEach(vm.filteredDialogs) { dialog in
                        NavigationLink(value: AppRoute.telegramChannel(url: dialog.url, title: dialog.title)) {
                            dialogRow(dialog)
                        }
                        .listRowBackground(palette.surface)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.background.ignoresSafeArea())
        .searchable(
            text: $bindableVM.dialogSearchQuery,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索我的对话与频道"
        )
        .refreshable {
            await vm.refreshStatus()
            if vm.status.loggedIn {
                _ = try? await vm.loadDialogs()
            }
        }
    }

    private func dialogRow(_ dialog: TelegramDialog) -> some View {
        let isSaved = dialog.url == TelegramViewModel.savedMessagesURL || dialog.kind == "saved"

        return HStack(spacing: 12) {
            DataURIImageView(dataURI: dialog.avatarDataURI) { image in
                image
                    .resizable()
                    .scaledToFill()
                    .frame(width: 40, height: 40)
                    .clipShape(Circle())
            } placeholder: {
                Circle()
                    .fill(isSaved ? palette.accent : palette.tintAccent)
                    .frame(width: 40, height: 40)
                    .overlay {
                        Image(systemName: iconForDialogKind(dialog.kind, isSaved: isSaved))
                            .foregroundStyle(isSaved ? palette.onAccent : palette.accent)
                    }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(dialog.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.text)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(labelForDialogKind(dialog.kind, isSaved: isSaved))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(palette.tintAccent, in: Capsule())

                    if !dialog.username.isEmpty {
                        Text("@\(dialog.username)")
                            .font(.caption2)
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                    } else if isSaved {
                        Text("tg://saved")
                            .font(.caption2.monospaced())
                            .foregroundStyle(palette.textQuaternary)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Actions

    private func openFromLinkInput(_ vm: TelegramViewModel) {
        feedbackTrigger += 1
        Task {
            do {
                try await vm.submitLinkInput()
                if let channel = vm.activeChannel {
                    router.push(.telegramChannel(url: channel.url, title: channel.title))
                }
            } catch {
                router.showToast("打开频道失败：\(error.localizedDescription)")
            }
        }
    }

    private func load(_ vm: TelegramViewModel) async {
        await vm.refreshStatus()
        if vm.status.loggedIn && vm.dialogs.isEmpty {
            _ = try? await vm.loadDialogs()
        }
        await consumePendingLinkIfNeeded()
    }

    private func consumePendingLinkIfNeeded() async {
        guard let vm = viewModel, vm.hasStatus else { return }
        let pending = router.pendingInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pending.isEmpty else { return }
        let isTG: Bool
        if pending == TelegramViewModel.savedMessagesURL {
            isTG = true
        } else {
            isTG = !(await env.panEngine.tgDetect(text: pending)).isEmpty
        }
        guard isTG else { return }
        router.pendingInputText = ""
        if vm.status.loggedIn {
            do {
                try await vm.submitLinkInput(pending)
                if let channel = vm.activeChannel {
                    router.push(.telegramChannel(url: channel.url, title: channel.title))
                }
            } catch {
                router.showToast("打开 Telegram 链接失败：\(error.localizedDescription)")
            }
        } else {
            vm.linkInput = pending
            requestedLoginTab = vm.status.hasAPI ? .qr : .api
            isLoginSheetPresented = true
        }
    }

    private func iconForDialogKind(_ kind: String, isSaved: Bool) -> String {
        if isSaved { return "bookmark.fill" }
        switch kind {
        case "channel": return "megaphone.fill"
        case "group", "supergroup": return "person.3.fill"
        case "bot": return "cpu"
        default: return "paperplane.fill"
        }
    }

    private func labelForDialogKind(_ kind: String, isSaved: Bool) -> String {
        if isSaved { return "收藏夹" }
        switch kind {
        case "channel": return "频道"
        case "group", "supergroup": return "群组"
        case "bot": return "机器人"
        default: return "对话"
        }
    }
}

/// Native push destination that opens a Telegram dialog asynchronously on appear so tapping a row pushes immediately.
struct TelegramDialogDestinationView: View {
    let url: String
    let title: String
    @Bindable var viewModel: TelegramViewModel

    @Environment(\.palette) private var palette
    @State private var loadError: String?

    var body: some View {
        Group {
            if let channel = viewModel.activeChannel, channel.url == url {
                TelegramChannelView(channel: channel, viewModel: viewModel)
            } else if let loadError {
                ContentUnavailableView {
                    Label("打开对话失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("重试") {
                        Task { await loadDialog() }
                    }
                    .buttonStyle(.bordered)
                }
                .background(palette.background.ignoresSafeArea())
            } else {
                ProgressView("正在打开对话…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.background.ignoresSafeArea())
            }
        }
        .navigationTitle(title.isEmpty ? "频道媒体" : title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: url) {
            if viewModel.activeChannel?.url != url {
                await loadDialog()
            }
        }
    }

    private func loadDialog() async {
        loadError = nil
        do {
            try await viewModel.openChannel(url: url)
        } catch {
            loadError = error.localizedDescription
        }
    }
}

#Preview {
    NavigationStack {
        TelegramView(showsMenuButton: false)
    }
    .environment(AppRouter())
    .environment(AppEnvironment.preview)
}
