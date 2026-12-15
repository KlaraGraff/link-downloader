import CoreKit
import SwiftUI

/// Dedicated kernel diagnostics, online yt-dlp core updater, and App version checker (PLAN.md §10 / M1 / M11 / WO-07).
struct RuntimeSelfCheckView: View {
    let viewModel: SettingsViewModel
    let appShortVersion: String

    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isResetConfirmPresented = false
    @State private var feedbackTrigger = 0

    private static let forkReleasesURL = URL(string: "https://github.com/KlaraGraff/link-downloader/releases")!

    var body: some View {
        Form {
            if let status = viewModel.statusMessage, !status.isEmpty {
                Section {
                    Label(status, systemImage: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(palette.ok)
                }
            }

            if let error = viewModel.errorMessage, !error.isEmpty {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(palette.error)
                }
            }

            selfCheckSection
            if viewModel.allowsOnlineCoreUpdate {
                coreUpdateSection
            }
            if viewModel.allowsSideloadAppUpdateCheck {
                appVersionSection
            }
        }
        .scrollContentBackground(.hidden)
        .background(palette.background.ignoresSafeArea())
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: viewModel.statusMessage)
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: viewModel.errorMessage)
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: viewModel.isUpdatingCore)
        .navigationTitle(viewModel.allowsOnlineCoreUpdate ? "内核自检与更新" : "内核自检")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(Motion.Feedback.buttonTap, trigger: feedbackTrigger)
        .confirmationDialog(
            "恢复内置解析内核？",
            isPresented: $isResetConfirmPresented,
            titleVisibility: .visible
        ) {
            Button("恢复内置版本", role: .destructive) {
                feedbackTrigger += 1
                Task { await viewModel.resetCoreOverride() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将移除在线更新下载的解析内核覆盖层，下次启动时恢复使用 App 内置版本。")
        }
    }

    // MARK: - Runtime Self-Check

    private var selfCheckSection: some View {
        Section {
            Button {
                feedbackTrigger += 1
                Task {
                    await viewModel.runRuntimeSelfCheck()
                    if let diag = viewModel.diagnostics {
                        env.runtimeDiagnostics = diag
                    }
                }
            } label: {
                HStack {
                    Label("一键运行内核自检", systemImage: "stethoscope")
                        .fontWeight(.medium)
                    Spacer()
                    if viewModel.isRunningSelfCheck {
                        ProgressView()
                    }
                }
            }
            .disabled(viewModel.isRunningSelfCheck)

            if let diag = viewModel.diagnostics {
                LabeledContent("运行状态") {
                    Text(diag.isReady ? "已就绪" : "未启动")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(diag.isReady ? palette.ok : palette.warning)
                }
                LabeledContent("Python 版本", value: diag.pythonVersion)
                LabeledContent("yt-dlp 版本", value: diag.ytdlpVersion)
                LabeledContent("已登记提取器", value: "\(diag.extractorCount) 个")
                LabeledContent("preload 耗时", value: "\(diag.preloadDurationMs) ms")
                if viewModel.allowsOnlineCoreUpdate {
                    LabeledContent("内核覆盖层") {
                        Text(diag.coreOverrideActive ? "在线更新版" : "内置版本")
                            .foregroundStyle(diag.coreOverrideActive ? palette.info : palette.textSecondary)
                    }
                    if let overrideErr = diag.coreOverrideError, !overrideErr.isEmpty {
                        Label("覆盖层加载失败（已自动回退内置版本）：\(overrideErr)", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(palette.warning)
                    }
                }
            } else {
                Text("点击上方按钮启动 Python 内核并检测提取器与预加载耗时。")
                    .font(.footnote)
                    .foregroundStyle(palette.textTertiary)
            }
        } header: {
            Text("Python 解析内核自检")
        }
    }

    // MARK: - Core Online Update

    @ViewBuilder
    private var coreUpdateSection: some View {
        @Bindable var bindableVM = viewModel

        Section {
            if let info = viewModel.coreInfo {
                LabeledContent("当前生效版本", value: info.currentVersion)
                LabeledContent("App 内置版本", value: info.bundledVersion)
                if !info.downloadedVersion.isEmpty {
                    LabeledContent("已下载更新版本", value: info.downloadedVersion)
                }
                if let err = info.overrideError, !err.isEmpty {
                    Text("覆盖层错误：\(err)")
                        .font(.caption)
                        .foregroundStyle(palette.error)
                }
            }

            Picker("更新通道", selection: $bindableVM.selectedCoreChannel) {
                ForEach(CoreUpdateChannel.allCases, id: \.self) { channel in
                    Text(channel.displayName).tag(channel)
                }
            }
            .pickerStyle(.segmented)

            Button {
                feedbackTrigger += 1
                Task { await viewModel.checkLatestCore(channel: viewModel.selectedCoreChannel) }
            } label: {
                HStack {
                    Label("检查解析内核更新", systemImage: "magnifyingglass")
                    Spacer()
                    if viewModel.isCheckingCore {
                        ProgressView()
                    }
                }
            }
            .disabled(viewModel.isCheckingCore || viewModel.isUpdatingCore)

            if let latest = viewModel.latestCoreCheck {
                LabeledContent("远端最新版本") {
                    HStack(spacing: 6) {
                        Text(latest.latestVersion)
                        Text(latest.hasUpdate ? "可更新" : "已是最新")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(latest.hasUpdate ? palette.onAccent : palette.ok)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                (latest.hasUpdate ? palette.brand : palette.ok.opacity(0.14)),
                                in: Capsule()
                            )
                    }
                }
            }

            if viewModel.isUpdatingCore, let progress = viewModel.coreUpdateProgress {
                let percent = Int((progress * 100).rounded())
                let clamped = min(max(progress, 0), 1)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("正在下载并验证解析内核…")
                            .font(.footnote)
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        Text("\(percent)%")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(palette.accent)
                            .contentTransition(.numericText())
                            .animation(
                                Motion.resolve(Motion.numericTransition, reduceMotion: reduceMotion),
                                value: percent
                            )
                    }
                    ProgressView(value: clamped)
                        .tint(palette.accent)
                        .animation(
                            Motion.resolve(Motion.progressBar, reduceMotion: reduceMotion),
                            value: clamped
                        )
                }
                .padding(.vertical, 4)
            } else {
                Button {
                    feedbackTrigger += 1
                    Task { await viewModel.installCoreUpdate(channel: viewModel.selectedCoreChannel) }
                } label: {
                    Label("在线更新解析内核（\(viewModel.selectedCoreChannel.displayName)）", systemImage: "arrow.down.circle")
                }
                .disabled(viewModel.isUpdatingCore)
            }

            if viewModel.coreInfo?.isOverrideActive == true || !(viewModel.coreInfo?.downloadedVersion.isEmpty ?? true) {
                Button(role: .destructive) {
                    isResetConfirmPresented = true
                } label: {
                    Label("恢复内置版本", systemImage: "arrow.counterclockwise")
                }
                .disabled(viewModel.isUpdatingCore)
            }
        } header: {
            Text("解析内核在线更新（yt-dlp）")
        } footer: {
            Text("当某些网站改版导致解析失败时，无需重装整个 App，可直接在线更新 yt-dlp 解析内核；重启 App 后生效。")
        }
    }

    // MARK: - App Release Check (No APK download)

    private var appVersionSection: some View {
        Section {
            LabeledContent("当前 App 版本", value: "v\(appShortVersion)")

            Button {
                feedbackTrigger += 1
                Task { await viewModel.checkAppUpdate(currentVersion: appShortVersion) }
            } label: {
                HStack {
                    Label("检查 App 新版本", systemImage: "app.badge")
                    Spacer()
                    if viewModel.isCheckingAppUpdate {
                        ProgressView()
                    }
                }
            }
            .disabled(viewModel.isCheckingAppUpdate)

            if let release = viewModel.latestAppRelease {
                if release.hasNewVersion {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("发现新版本 v\(release.version)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.accent)
                            Spacer()
                            if !release.publishedAt.isEmpty {
                                Text(release.publishedAt)
                                    .font(.caption)
                                    .foregroundStyle(palette.textTertiary)
                            }
                        }

                        if !release.notes.isEmpty {
                            Text(release.notes)
                                .font(.footnote)
                                .foregroundStyle(palette.textSecondary)
                        }

                        Link(destination: release.pageURL ?? Self.forkReleasesURL) {
                            Label("前往 GitHub 发布页查看 IPA / AltStore 源", systemImage: "arrow.up.right.square")
                                .font(.subheadline.weight(.medium))
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    Label("当前已是最新版本", systemImage: "checkmark.circle")
                        .font(.footnote)
                        .foregroundStyle(palette.ok)
                }
            }
        } header: {
            Text("App 版本检查（侧载）")
        } footer: {
            Text("iOS 端不支持应用内自动安装安装包；有新版本时可前往发布页下载未签名 IPA，或通过 AltStore / SideStore 源自动更新。")
        }
    }
}

#Preview {
    NavigationStack {
        RuntimeSelfCheckView(viewModel: SettingsViewModel(), appShortVersion: "0.1.0")
    }
    .environment(AppEnvironment.preview)
}
