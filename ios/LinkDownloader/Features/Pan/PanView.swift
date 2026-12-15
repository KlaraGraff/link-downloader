import PanKit
import SwiftUI

/// Pan share browsing screen (Baidu / Quark / 123 / Mega / PikPak / Magnet) with account management and captcha support.
struct PanView: View {
    let showsMenuButton: Bool

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var viewModel: PanViewModel?
    @State private var isAccountsSheetPresented: Bool = false
    @State private var feedbackTrigger: Int = 0

    var body: some View {
        NavigationStack {
            Group {
                if let vm = viewModel {
                    panContent(vm)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(palette.background.ignoresSafeArea())
                }
            }
            .navigationTitle("网盘")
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

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isAccountsSheetPresented = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "person.crop.circle")
                            Text("账号")
                                .font(.subheadline)
                        }
                    }
                    .accessibilityLabel("网盘账号管理")
                }
            }
        }
        .sheet(isPresented: $isAccountsSheetPresented) {
            if let vm = viewModel {
                PanAccountsSheet(viewModel: vm)
            }
        }
        .sheet(item: Binding(
            get: { viewModel?.activeCaptcha },
            set: { newValue in
                if newValue == nil {
                    viewModel?.activeCaptcha = nil
                }
            }
        )) { challenge in
            if let vm = viewModel {
                PanCaptchaSheet(challenge: challenge, viewModel: vm)
            }
        }
        .sensoryFeedback(Motion.Feedback.submitLink, trigger: feedbackTrigger)
        .task {
            if viewModel == nil {
                let vm = PanViewModel(panEngine: env.panEngine, library: env.core.library)
                viewModel = vm
                vm.startEventListener()
                await vm.refreshAccounts()
                await vm.checkPendingCaptchas()
            }
            await consumePendingLinkIfNeeded()
        }
        .onDisappear {
            viewModel?.stopEventListener()
        }
        .onChange(of: router.pendingInputText) { _, _ in
            Task { await consumePendingLinkIfNeeded() }
        }
    }

    @ViewBuilder
    private func panContent(_ vm: PanViewModel) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                linkInputCard(vm)

                if let error = vm.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(palette.warning)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        Button {
                            vm.errorMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(12)
                    .background(palette.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                }

                if vm.shares.isEmpty {
                    emptySharesView
                } else {
                    LazyVStack(spacing: 14) {
                        ForEach(vm.shares) { share in
                            PanShareCardView(
                                share: share,
                                viewModel: vm,
                                onOpenAccounts: { isAccountsSheetPresented = true },
                                onTasksAdded: { result in
                                    handleTasksAdded(result)
                                }
                            )
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: vm.shares.map(\.id))
                }
            }
            .padding(16)
        }
        .background(palette.background.ignoresSafeArea())
        .refreshable {
            await vm.refreshAccounts()
            await vm.checkPendingCaptchas()
        }
    }

    private func linkInputCard(_ vm: PanViewModel) -> some View {
        @Bindable var bindableVM = vm

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("粘贴百度 / 夸克 / 123 / Mega / PikPak / 磁力链接…", text: $bindableVM.inputText, axis: .vertical)
                    .lineLimit(1...3)
                    .font(AppTypography.composerInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit {
                        submitCurrentInput()
                    }
            }
            .padding(12)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 10) {
                PasteButton(payloadType: String.self) { items in
                    guard let pasted = items.first, !pasted.isEmpty else { return }
                    viewModel?.inputText = pasted
                    feedbackTrigger += 1
                    Task {
                        if let vm = viewModel {
                            _ = await vm.submitInput(pasted)
                        }
                    }
                }
                .buttonBorderShape(.capsule)
                .tint(palette.accent)

                Button {
                    isAccountsSheetPresented = true
                } label: {
                    let loggedInCount = viewModel?.accounts.filter { $0.loggedIn && !$0.expired }.count ?? 0
                    Label(
                        loggedInCount > 0 ? "已登 \(loggedInCount) 个账号" : "账号管理",
                        systemImage: "person.badge.key"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)

                Spacer()

                Button {
                    submitCurrentInput()
                } label: {
                    Label("解析", systemImage: "arrow.up.circle.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .disabled(vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var emptySharesView: some View {
        ContentUnavailableView {
            Label("粘贴网盘分享链接", systemImage: "externaldrive")
        } description: {
            Text("支持百度网盘、夸克网盘、123云盘、Mega、PikPak 分享及磁力链接。可直接浏览目录树、搜索文件并批量加入下载队列。")
        } actions: {
            Button("管理网盘账号") {
                isAccountsSheetPresented = true
            }
            .buttonStyle(.bordered)
        }
        .padding(.top, 24)
    }

    private func submitCurrentInput() {
        guard let vm = viewModel else { return }
        feedbackTrigger += 1
        Task {
            let count = await vm.submitInput()
            if count > 0 {
                router.showToast("正在打开 \(count) 个网盘分享")
            }
        }
    }

    private func handleTasksAdded(_ result: PanAddTasksResult) {
        if !result.added.isEmpty {
            env.activeTaskCount += result.added.count
            let suffix = result.errors.isEmpty ? "" : "（\(result.errors.count) 项失败）"
            router.showToast("已加入下载队列 \(result.added.count) 项\(suffix)")
        } else if let firstError = result.errors.first {
            router.showToast("添加失败：\(firstError)")
        } else {
            router.showToast("未添加任何下载任务")
        }
    }

    private func consumePendingLinkIfNeeded() async {
        guard let vm = viewModel else { return }
        let pending = router.pendingInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pending.isEmpty else { return }
        let detected = await env.panEngine.detectAll(text: pending).filter { $0.provider != .telegram }
        guard !detected.isEmpty else { return }
        router.pendingInputText = ""
        _ = await vm.submitInput(pending)
    }
}

#Preview {
    PanView(showsMenuButton: true)
        .environment(AppRouter())
        .environment(AppEnvironment.preview)
}
