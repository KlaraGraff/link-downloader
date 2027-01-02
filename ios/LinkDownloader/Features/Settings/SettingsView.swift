import CoreKit
import PhotosUI
import SwiftUI
import UIKit

/// Native SwiftUI `Form` settings screen mirroring Android's settings sections (PLAN.md §2 / §4 / §10 / WO-07).
struct SettingsView: View {
    let showsMenuButton: Bool
    var showsDismissButton: Bool = false
    var externalViewModel: SettingsViewModel? = nil

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    @State private var localViewModel: SettingsViewModel?
    @State private var selectedAvatarPhoto: PhotosPickerItem?
    @State private var nicknameSaveTask: Task<Void, Never>?
    @State private var proxyDraft: String = ""
    @State private var isLoginSheetPresented: Bool = false
    @State private var isFileNamingPresented: Bool = false
    @State private var feedbackTrigger = 0

    private var viewModel: SettingsViewModel? {
        externalViewModel ?? localViewModel
    }

    var body: some View {
        Group {
            if let vm = viewModel {
                settingsForm(vm: vm)
            } else {
                ProgressView("正在加载设置…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("设置")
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

            if showsDismissButton {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        router.dismissSettings()
                        dismiss()
                    }
                }
            }
        }
        .sheet(isPresented: $isLoginSheetPresented) {
            LoginView()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sensoryFeedback(Motion.Feedback.buttonTap, trigger: feedbackTrigger)
        .task {
            if let existing = externalViewModel {
                proxyDraft = existing.preferences.proxyURL
            } else if localViewModel == nil {
                let vm = SettingsViewModel(
                    pythonRuntime: env.core.pythonRuntime,
                    coreUpdateService: env.core.coreUpdateService,
                    netGuard: env.core.netGuard,
                    preferencesStore: env.core.preferencesStore,
                    panEngine: env.panEngine
                )
                localViewModel = vm
                await vm.load()
                proxyDraft = vm.preferences.proxyURL
                syncEnvironmentFromPreferences(vm.preferences)
                Self.syncAvatarData(vm.avatarImageData, to: env)
                if let diag = vm.diagnostics {
                    env.runtimeDiagnostics = diag
                }
            }
        }
        .onChange(of: externalViewModel?.preferences.proxyURL) { _, newValue in
            if let newValue, proxyDraft.isEmpty {
                proxyDraft = newValue
            }
        }
    }

    @ViewBuilder
    private func settingsForm(vm: SettingsViewModel) -> some View {
        Form {
            personalAndAppearanceSection(vm: vm)
            downloadAndStorageSection(vm: vm)
            parsingSection(vm: vm)
            defaultExtrasSection(vm: vm)
            networkGuardSection(vm: vm)
            networkProxySection(vm: vm)
            accountSection
            runtimeAndUpdateSection(vm: vm)
            aboutAndLicensesSection
            termsAndDisclaimerSection
        }
        .scrollContentBackground(.hidden)
        .onChange(of: selectedAvatarPhoto) { _, newItem in
            guard let newItem else { return }
            Task {
                defer { selectedAvatarPhoto = nil }
                do {
                    if let data = try await newItem.loadTransferable(type: Data.self) {
                        await vm.saveAvatar(from: data)
                        Self.syncAvatarData(vm.avatarImageData, to: env)
                        if let message = vm.statusMessage {
                            router.showToast(message)
                        }
                    }
                } catch {
                    vm.errorMessage = "读取相册图片失败：\(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - Section 1: 个人与外观

    @ViewBuilder
    private func personalAndAppearanceSection(vm: SettingsViewModel) -> some View {
        let themeBinding = Binding<AppThemeMode>(
            get: { AppThemeMode(rawValue: vm.preferences.themeRawValue) ?? env.themeMode },
            set: { newMode in
                vm.preferences.themeRawValue = newMode.rawValue
                env.themeMode = newMode
                persistPreferences(vm)
            }
        )

        let oledBinding = Binding<Bool>(
            get: { vm.preferences.oledDark },
            set: { newValue in
                vm.preferences.oledDark = newValue
                env.oledDark = newValue
                persistPreferences(vm)
            }
        )

        let nicknameBinding = Binding<String>(
            get: { vm.preferences.nickname },
            set: { newValue in
                vm.preferences.nickname = newValue
                env.nickname = newValue
                scheduleNicknameSave(vm)
            }
        )

        Section("个人与外观") {
            HStack(spacing: 14) {
                avatarPreview(image: vm.avatarImage, nickname: vm.preferences.nickname)

                VStack(alignment: .leading, spacing: 4) {
                    PhotosPicker(selection: $selectedAvatarPhoto, matching: .images) {
                        Label(
                            vm.avatarImageData == nil ? "选择头像" : "更换头像",
                            systemImage: "photo.on.rectangle.angled"
                        )
                        .font(.subheadline.weight(.medium))
                    }
                    .disabled(vm.isProcessingAvatar)

                    if vm.isProcessingAvatar {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("正在裁剪并保存…")
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }
                    } else {
                        Text("自动居中裁剪为正方形保存至本地")
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                    }
                }

                Spacer()

                if vm.avatarImageData != nil {
                    Button(role: .destructive) {
                        feedbackTrigger += 1
                        Task {
                            await vm.removeAvatar()
                            Self.syncAvatarData(vm.avatarImageData, to: env)
                            router.showToast("已移除自定义头像")
                        }
                    } label: {
                        Text("移除")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.vertical, 4)

            TextField("首页称呼（留空不显示）", text: nicknameBinding)
                .submitLabel(.done)
                .onSubmit {
                    persistPreferences(vm)
                }

            Picker("外观主题", selection: themeBinding) {
                ForEach(AppThemeMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            Toggle("深色模式使用纯黑（OLED）", isOn: oledBinding)
        }
    }

    // MARK: - Section 2: 下载与保存

    @ViewBuilder
    private func downloadAndStorageSection(vm: SettingsViewModel) -> some View {
        @Bindable var bindableVM = vm

        Section {
            Picker("默认保存位置", selection: $bindableVM.preferences.saveDestination) {
                ForEach(SaveDestination.allCases, id: \.self) { destination in
                    Text(destination.displayName).tag(destination)
                }
            }
            .onChange(of: vm.preferences.saveDestination) { _, _ in
                persistPreferences(vm)
            }

            Button {
                feedbackTrigger += 1
                isFileNamingPresented = true
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("文件命名格式")
                            .foregroundStyle(palette.text)
                        Text(vm.fileNaming.sample)
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.textQuaternary)
                }
            }
            .sheet(isPresented: $isFileNamingPresented) {
                FileNameBuilderSheet(rules: vm.fileNaming) { rules in
                    vm.fileNaming = rules
                    persistPreferences(vm)
                }
            }

            Picker("编码偏好", selection: $bindableVM.preferences.codecPreference) {
                ForEach(CodecPreference.allCases, id: \.self) { codec in
                    Text(codec.displayName).tag(codec)
                }
            }
            .onChange(of: vm.preferences.codecPreference) { _, _ in
                persistPreferences(vm)
            }

            Toggle("显示 HDR / 杜比视界版本", isOn: $bindableVM.preferences.showHDR)
                .onChange(of: vm.preferences.showHDR) { _, _ in
                    persistPreferences(vm)
                }

            Toggle("小说默认存成 EPUB", isOn: $bindableVM.preferences.prefersNovelEPUB)
                .onChange(of: vm.preferences.prefersNovelEPUB) { _, _ in
                    persistPreferences(vm)
                }

            Stepper(
                value: $bindableVM.preferences.connectionsPerFile,
                in: 1...32
            ) {
                LabeledContent("每文件连接数", value: "\(vm.preferences.connectionsPerFile)")
            }
            .onChange(of: vm.preferences.connectionsPerFile) { _, _ in
                persistPreferences(vm)
            }

            Stepper(
                value: $bindableVM.preferences.maxConcurrentDownloads,
                in: 1...3
            ) {
                LabeledContent("同时下载任务数", value: "\(vm.preferences.maxConcurrentDownloads)")
            }
            .onChange(of: vm.preferences.maxConcurrentDownloads) { _, _ in
                persistPreferences(vm)
            }
        } header: {
            Text("下载与保存")
        } footer: {
            Text("不支持硬件播放的编码（如老机型 AV1）会自动保存到「文件」App 目录；VP9/WebM 清晰度在 iOS 端自动隐藏。")
        }
    }

    // MARK: - 链接解析

    @ViewBuilder
    private func parsingSection(vm: SettingsViewModel) -> some View {
        @Bindable var bindableVM = vm

        Section {
            Picker("解析结果留多久", selection: $bindableVM.preferences.keepParsedMinutes) {
                ForEach(SettingsViewModel.keepParsedChoices, id: \.self) { minutes in
                    Text(SettingsViewModel.keepParsedLabel(minutes)).tag(minutes)
                }
            }
            .onChange(of: vm.preferences.keepParsedMinutes) { _, _ in
                persistPreferences(vm)
            }

            Button("清空解析结果") {
                feedbackTrigger += 1
                Task {
                    await vm.clearParsedResults()
                    if let message = vm.statusMessage {
                        router.showToast(message)
                    }
                }
            }
            .disabled(vm.isClearingParsedResults)

            Stepper(value: $bindableVM.preferences.parseGapSeconds, in: 0...SettingsViewModel.maxParseGapSeconds) {
                LabeledContent(
                    "批量解析间隔",
                    value: vm.preferences.parseGapSeconds == 0 ? "自动" : "\(vm.preferences.parseGapSeconds) 秒"
                )
            }
            .onChange(of: vm.preferences.parseGapSeconds) { _, _ in
                persistPreferences(vm)
            }
        } header: {
            Text("链接解析")
        } footer: {
            Text("有效期内再次解析同一链接，直接用上次的结果。自动间隔时，抖音超过 5 条会逐步放慢。手动可设同一网站链接之间的平均间隔（1～30 秒）。间隔太短容易触发验证。")
        }
    }

    // MARK: - Section 3: 默认附加项

    @ViewBuilder
    private func defaultExtrasSection(vm: SettingsViewModel) -> some View {
        @Bindable var bindableVM = vm

        Section("默认附加项") {
            Toggle("同时下载字幕", isOn: $bindableVM.preferences.defaultDownloadFlags.subtitles)
                .onChange(of: vm.preferences.defaultDownloadFlags.subtitles) { _, _ in
                    persistPreferences(vm)
                }

            Toggle("同时保存封面", isOn: $bindableVM.preferences.defaultDownloadFlags.cover)
                .onChange(of: vm.preferences.defaultDownloadFlags.cover) { _, _ in
                    persistPreferences(vm)
                }

            Toggle("默认开启 B站弹幕版", isOn: $bindableVM.preferences.defaultDownloadFlags.danmaku)
                .onChange(of: vm.preferences.defaultDownloadFlags.danmaku) { _, _ in
                    persistPreferences(vm)
                }
        }
    }

    // MARK: - Section 4: 后台与流量保护

    @ViewBuilder
    private func networkGuardSection(vm: SettingsViewModel) -> some View {
        @Bindable var bindableVM = vm

        Section {
            Picker("使用移动数据时", selection: $bindableVM.preferences.meteredPolicy) {
                Text("暂停并询问").tag(MeteredNetworkPolicy.ask)
                Text("照常下载").tag(MeteredNetworkPolicy.allow)
                Text("仅 Wi-Fi 下载").tag(MeteredNetworkPolicy.wifiOnly)
            }
            .onChange(of: vm.preferences.meteredPolicy) { _, _ in
                persistPreferences(vm)
            }
        } header: {
            Text("后台与流量保护")
        } footer: {
            Text("切换至蜂窝流量或低数据模式时，将按上述策略自动暂停并询问或仅在 Wi-Fi 下继续下载。")
        }
    }

    @ViewBuilder
    private func networkProxySection(vm: SettingsViewModel) -> some View {
        Section {
            HStack(spacing: 8) {
                TextField("留空跟随系统（如 http://127.0.0.1:7890）", text: $proxyDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.done)
                    .onSubmit {
                        saveProxy(vm)
                    }

                Button("保存") {
                    feedbackTrigger += 1
                    saveProxy(vm)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if !proxyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !vm.preferences.proxyURL.isEmpty {
                Button("清空并跟随系统代理") {
                    feedbackTrigger += 1
                    proxyDraft = ""
                    saveProxy(vm)
                }
                .font(.footnote)
            }

            if let error = vm.proxyErrorMessage, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(palette.error)
            }
        } header: {
            Text("网络代理（HTTP / SOCKS5）")
        } footer: {
            Text("可选填写 HTTP 或 SOCKS5 代理（例如 http://127.0.0.1:7890 或 socks5://127.0.0.1:1080）。留空时会在启动与切回前台时自动读取系统代理，并同步至视频解析与 Telegram / Mega / PikPak。")
        }
    }

    // MARK: - Section 5: 网站登录

    private var accountSection: some View {
        Section("登录与 Cookie") {
            Button {
                feedbackTrigger += 1
                isLoginSheetPresented = true
            } label: {
                HStack {
                    Label("网站登录与 B站账号", systemImage: "person.badge.key")
                        .foregroundStyle(palette.text)
                    Spacer()
                    Text("管理")
                        .font(.subheadline)
                        .foregroundStyle(palette.textTertiary)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.textQuaternary)
                }
            }
        }
    }

    // MARK: - Section 6: 内核自检与更新

    @ViewBuilder
    private func runtimeAndUpdateSection(vm: SettingsViewModel) -> some View {
        let sectionTitle = (vm.allowsOnlineCoreUpdate || vm.allowsSideloadAppUpdateCheck)
            ? "内核自检与更新"
            : "内核自检"
        let linkTitle = vm.allowsOnlineCoreUpdate ? "内核自检与在线更新" : "内核自检"

        Section(sectionTitle) {
            NavigationLink(value: SettingsRoute.runtimeSelfCheck) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(linkTitle)
                        .foregroundStyle(palette.text)
                    Text(runtimeSummaryLine(vm: vm))
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                }
            }

            if vm.allowsSideloadAppUpdateCheck {
                Button {
                    feedbackTrigger += 1
                    Task {
                        await vm.checkAppUpdate(
                            currentVersion: appShortVersion,
                            buildVersion: appBuildVersion
                        )
                        if let message = vm.statusMessage {
                            router.showToast(message)
                        }
                    }
                } label: {
                    HStack {
                        Label("检查 App 新版本", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(palette.text)
                        Spacer()
                        if vm.isCheckingAppUpdate {
                            ProgressView()
                        } else if let release = vm.latestAppRelease, release.hasNewVersion {
                            Text(AppVersionFormatter.displayVersion(release.version))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.onAccent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(palette.brand, in: Capsule())
                        }
                    }
                }
                .disabled(vm.isCheckingAppUpdate)

                if let release = vm.latestAppRelease, release.hasNewVersion {
                    AppReleaseNotesView(
                        release: release,
                        linkTitle: "前往发布页 / AltStore 源更新至 \(AppVersionFormatter.displayVersion(release.version))",
                        linkFont: .footnote.weight(.medium),
                        fallbackURL: AppReleaseInfo.defaultReleasesURL
                    )
                }
            }
        }
    }

    // MARK: - Section 7: 关于与许可

    private var aboutAndLicensesSection: some View {
        Section("关于与开源许可") {
            LabeledContent("版本", value: appDisplayVersion)
            LabeledContent("分发版本", value: AppEnvironment.distribution.displayName)
            LabeledContent("协议", value: "GPL-3.0")

            NavigationLink(value: SettingsRoute.licenses) {
                Label("开源许可与非官方声明", systemImage: "doc.text.magnifyingglass")
            }

            Text("非官方 iOS 移植分支（KlaraGraff/link-downloader），原作者不提供 iOS 支持。")
                .font(.footnote)
                .foregroundStyle(palette.textTertiary)
        }
    }

    // MARK: - Section 8: 使用条款与免责声明

    private var termsAndDisclaimerSection: some View {
        Section("使用条款与免责声明") {
            TermsSummaryBlockView()
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func avatarPreview(image: UIImage?, nickname: String) -> some View {
        if let uiImage = image {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFill()
                .frame(width: 52, height: 52)
                .clipShape(Circle())
                .overlay(Circle().stroke(palette.border, lineWidth: 1))
        } else {
            let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            let initial = trimmed.first.map(String.init) ?? "链"
            Circle()
                .fill(palette.tintAccent)
                .frame(width: 52, height: 52)
                .overlay {
                    Text(initial)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
        }
    }

    private func runtimeSummaryLine(vm: SettingsViewModel) -> String {
        let py = vm.diagnostics?.pythonVersion ?? "Python 3.13"
        let ytdlp = vm.coreInfo?.currentVersion ?? vm.diagnostics?.ytdlpVersion ?? "未检测"
        return "\(py) · yt-dlp \(ytdlp)"
    }

    private func syncEnvironmentFromPreferences(_ prefs: AppPreferences) {
        if let mode = AppThemeMode(rawValue: prefs.themeRawValue) {
            env.themeMode = mode
        }
        env.oledDark = prefs.oledDark
        env.nickname = prefs.nickname
    }

    static func syncAvatarData(_ data: Data?, to environment: AppEnvironment) {
        environment.updateAvatar(data: data)
    }

    private func persistPreferences(_ vm: SettingsViewModel) {
        Task { await vm.savePreferences() }
    }

    private func saveProxy(_ vm: SettingsViewModel) {
        let draft = proxyDraft
        Task {
            let ok = await vm.saveProxy(draft)
            if ok {
                proxyDraft = vm.preferences.proxyURL
                if let message = vm.statusMessage {
                    router.showToast(message)
                }
            }
        }
    }

    private func scheduleNicknameSave(_ vm: SettingsViewModel) {
        nicknameSaveTask?.cancel()
        nicknameSaveTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            await vm.savePreferences()
        }
    }

    private var appShortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.8.1"
    }

    private var appBuildVersion: String? {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    private var appDisplayVersion: String {
        // Set by ios/Scripts/name_test_build.py, because the Home Screen has no room for a test build's full name.
        Bundle.main.object(forInfoDictionaryKey: "LDTestName") as? String
            ?? AppVersionFormatter.displayVersion(shortVersion: appShortVersion, buildVersion: appBuildVersion)
    }
}

#Preview {
    NavigationStack {
        SettingsView(showsMenuButton: false, showsDismissButton: true)
    }
    .environment(AppRouter())
    .environment(AppEnvironment.preview)
}
