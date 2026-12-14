import SwiftUI

/// Home screen: Claude-style greeting empty state + bottom link composer with native `PasteButton` (no parsing in M0).
struct HomeView: View {
    let showsMenuButton: Bool

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var inputText: String = ""
    @State private var greeting: String = Greetings.pick(nickname: "")
    @State private var greetingSlot: String = Greetings.slot()
    @State private var pasteTriggerCount: Int = 0
    @State private var submitTriggerCount: Int = 0
    @FocusState private var isInputFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                emptyHero
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isInputFocused = false
                    }

                composerBar
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
            .background(palette.background.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if showsMenuButton {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            isInputFocused = false
                            withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                                router.isSidebarOpen = true
                            }
                        } label: {
                            Image(systemName: "line.3.horizontal")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(palette.text)
                        }
                        .accessibilityLabel("打开侧边栏")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        router.navigate(to: .tasks)
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(palette.text)
                            if env.activeTaskCount > 0 {
                                Text("\(env.activeTaskCount)")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(palette.onAccent)
                                    .padding(.horizontal, 4)
                                    .background(palette.brand, in: Capsule())
                                    .offset(x: 6, y: -5)
                            }
                        }
                    }
                    .accessibilityLabel("下载列表")
                }
            }
            .onAppear {
                refreshGreetingIfNeeded()
                syncPendingInput()
            }
            .onChange(of: router.pendingInputText) { _, _ in
                syncPendingInput()
            }
            .onChange(of: env.nickname) { _, newName in
                greeting = Greetings.pick(nickname: newName, avoiding: greeting)
            }
        }
    }

    private var emptyHero: some View {
        VStack(spacing: 16) {
            SparkMark(size: 50, busy: !env.isEngineReady)

            Text(greeting)
                .font(AppTypography.greeting)
                .foregroundStyle(palette.text)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            Text("粘贴视频、网盘、磁力或 Telegram 链接即可开始")
                .font(AppTypography.sans(size: 14, weight: .regular, relativeTo: .subheadline))
                .foregroundStyle(palette.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .padding(.bottom, 36)
    }

    private var composerBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(
                "粘贴视频、网盘、磁力或 Telegram 链接…",
                text: $inputText,
                axis: .vertical
            )
            .font(AppTypography.composerInput)
            .foregroundStyle(palette.text)
            .lineLimit(1...5)
            .focused($isInputFocused)
            .submitLabel(.go)
            .onSubmit {
                submitCurrentInput()
            }

            HStack(spacing: 10) {
                Menu {
                    Button {
                        router.activeSheet = .qrScanner
                    } label: {
                        Label("扫二维码 / 识别图片", systemImage: "qrcode.viewfinder")
                    }

                    Button {
                        router.activeSheet = .login
                    } label: {
                        Label("网站登录信息", systemImage: "globe")
                    }

                    Button {
                        router.navigate(to: .pan)
                    } label: {
                        Label("网盘分享", systemImage: "externaldrive")
                    }

                    Button {
                        router.navigate(to: .telegram)
                    } label: {
                        Label("我的 Telegram 对话", systemImage: "paperplane")
                    }

                    Divider()

                    Button {
                        router.navigate(to: .settings)
                    } label: {
                        Label("下载与外观设置", systemImage: "slider.horizontal.3")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(palette.text)
                        .frame(width: 36, height: 36)
                        .background(palette.subtle, in: Circle())
                        .overlay(Circle().stroke(palette.border, lineWidth: 1))
                }
                .accessibilityLabel("更多操作")

                // Native iOS PasteButton reads clipboard without triggering the system permission alert (PLAN.md §2).
                PasteButton(payloadType: String.self) { items in
                    guard let pasted = items.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !pasted.isEmpty else {
                        router.showToast("剪贴板里没有可用的文字链接")
                        return
                    }
                    withAnimation(Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion)) {
                        inputText = pasted
                    }
                    pasteTriggerCount += 1
                    router.showToast("已粘贴链接（解析功能将于 M1/M2 接入）")
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(palette.accent)
                .sensoryFeedback(Motion.Feedback.pasteSuccess, trigger: pasteTriggerCount)

                Spacer(minLength: 4)

                if !trimmedInput.isEmpty {
                    Button {
                        withAnimation(Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion)) {
                            inputText = ""
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(palette.textQuaternary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空输入")
                }

                Button {
                    submitCurrentInput()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(trimmedInput.isEmpty ? palette.textTertiary : palette.onAccent)
                        .frame(width: 36, height: 36)
                        .background(
                            trimmedInput.isEmpty ? palette.subtle : palette.accent,
                            in: Circle()
                        )
                }
                .buttonStyle(ClaudePressButtonStyle())
                .disabled(trimmedInput.isEmpty)
                .sensoryFeedback(Motion.Feedback.submitLink, trigger: submitTriggerCount)
                .accessibilityLabel("解析链接")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
        .shadow(color: .black.opacity(palette.isDark ? 0.25 : 0.06), radius: 10, y: 3)
        .animation(Motion.resolve(Motion.composerExpand, reduceMotion: reduceMotion), value: trimmedInput.isEmpty)
    }

    private var trimmedInput: String {
        inputText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submitCurrentInput() {
        guard !trimmedInput.isEmpty else { return }
        isInputFocused = false
        submitTriggerCount += 1
        // M0 intentionally performs no parsing yet; M1/M2 wires CoreKit.ParseService.
        router.showToast("已收到链接，解析内核将于 M1/M2 接入")
    }

    private func refreshGreetingIfNeeded() {
        let currentSlot = Greetings.slot()
        if currentSlot != greetingSlot {
            greetingSlot = currentSlot
            greeting = Greetings.pick(nickname: env.nickname, avoiding: greeting)
        }
    }

    private func syncPendingInput() {
        guard !router.pendingInputText.isEmpty else { return }
        inputText = router.pendingInputText
        router.pendingInputText = ""
    }
}

#Preview {
    HomeView(showsMenuButton: true)
        .environment(AppRouter())
        .environment(AppEnvironment.preview)
}
