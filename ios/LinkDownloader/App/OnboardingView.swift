import SwiftUI

/// Persistence helper for the first-launch onboarding tour flag (`UserDefaults` key `tour_shown`, #56).
enum OnboardingState {
    static let tourShownKey = "tour_shown"

    static func shouldShow(userDefaults: UserDefaults = .standard) -> Bool {
        !userDefaults.bool(forKey: tourShownKey)
    }

    static func markShown(userDefaults: UserDefaults = .standard) {
        userDefaults.set(true, forKey: tourShownKey)
    }

    static func reset(userDefaults: UserDefaults = .standard) {
        userDefaults.removeObject(forKey: tourShownKey)
    }
}

struct OnboardingHighlight: Identifiable, Equatable, Sendable {
    let id: String
    let systemImage: String
    let text: String

    init(systemImage: String, text: String) {
        self.id = "\(systemImage)-\(text)"
        self.systemImage = systemImage
        self.text = text
    }
}

struct OnboardingPage: Identifiable, Equatable, Sendable {
    let id: Int
    let systemImage: String
    let usesSparkMark: Bool
    let title: String
    let subtitle: String
    let highlights: [OnboardingHighlight]
}

/// First-launch 3-page native `TabView(.page)` onboarding sheet (#56 part 1).
struct OnboardingView: View {
    let onFinish: () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentPage: Int = 0

    static let pages: [OnboardingPage] = [
        OnboardingPage(
            id: 0,
            systemImage: "sparkles",
            usesSparkMark: true,
            title: "复制链接或系统分享，一键解析",
            subtitle: "在任意 App 点「分享 → 链接解析下载器」，或复制分享文案后回到首页轻点「粘贴」，即可自动识别视频、图文、网盘与磁力链接。",
            highlights: [
                OnboardingHighlight(systemImage: "doc.on.clipboard", text: "支持整段分享文字、多条链接混合粘贴与扫码识别"),
                OnboardingHighlight(systemImage: "square.and.arrow.up", text: "支持 iOS 系统分享菜单直接唤起主 App 开始解析"),
                OnboardingHighlight(systemImage: "slider.horizontal.3", text: "自由选择清晰度、字幕、封面、弹幕或只截取片段")
            ]
        ),
        OnboardingPage(
            id: 1,
            systemImage: "arrow.down.circle.fill",
            usesSparkMark: false,
            title: "视频、网盘与 Telegram 一站下载",
            subtitle: "覆盖 B站、YouTube、抖音、小红书、X 等上千站点，内置百度 / 夸克 / 123 / Mega / PikPak 网盘、磁力种子与 Telegram 频道下载。",
            highlights: [
                OnboardingHighlight(systemImage: "photo.on.rectangle.angled", text: "视频与实况照片（Live Photo）默认保存到系统「照片」App"),
                OnboardingHighlight(systemImage: "folder.fill", text: "网盘文件、种子、字幕与评论导出统一归档至「文件」App"),
                OnboardingHighlight(systemImage: "antenna.radiowaves.left.and.right", text: "切至移动数据时自动提醒流量保护，避免大文件误耗流量")
            ]
        ),
        OnboardingPage(
            id: 2,
            systemImage: "lock.shield.fill",
            usesSparkMark: false,
            title: "登录加密存本机，随时查看帮助",
            subtitle: "需要高画质或登录权限时，可在内置浏览器登录或保存二维码到相册自扫；访问海外站点开启系统代理或填写手动代理即可。",
            highlights: [
                OnboardingHighlight(systemImage: "key.fill", text: "登录凭据使用系统钥匙串 AES-256 加密，仅保留在你的设备本地"),
                OnboardingHighlight(systemImage: "qrcode", text: "单台 iPhone 也能保存网盘或 B站二维码到相册并打开对应 App 扫码"),
                OnboardingHighlight(systemImage: "questionmark.circle", text: "遇到解析失败或操作疑问，可随时在侧边栏「新手帮助」中查阅")
            ]
        )
    ]

    private var isLastPage: Bool {
        currentPage >= Self.pages.count - 1
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TabView(selection: $currentPage) {
                    ForEach(Self.pages) { page in
                        pageContent(page)
                            .tag(page.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .always))
                .indexViewStyle(.page(backgroundDisplayMode: .interactive))

                Divider()
                    .overlay(palette.border)

                bottomBar
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("欢迎使用")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isLastPage ? "完成" : "跳过") {
                        onFinish()
                    }
                    .foregroundStyle(isLastPage ? palette.accent : palette.textTertiary)
                }
            }
        }
    }

    private func pageContent(_ page: OnboardingPage) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(palette.tintAccent)
                            .frame(width: 56, height: 56)
                        if page.usesSparkMark {
                            SparkMark(size: 32)
                        } else {
                            Image(systemName: page.systemImage)
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(palette.accent)
                        }
                    }

                    Text("第 \(page.id + 1) / \(Self.pages.count) 步")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.tintAccent, in: Capsule())
                }
                .padding(.top, 8)

                Text(page.title)
                    .font(AppTypography.serif(size: 26, weight: .regular, relativeTo: .title2))
                    .foregroundStyle(palette.text)

                Text(page.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .lineSpacing(4)

                VStack(alignment: .leading, spacing: 12) {
                    ForEach(page.highlights) { item in
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: item.systemImage)
                                .font(.body.weight(.medium))
                                .foregroundStyle(palette.accent)
                                .frame(width: 24, height: 24)
                                .padding(.top, 1)

                            Text(item.text)
                                .font(.subheadline)
                                .foregroundStyle(palette.text)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(palette.border, lineWidth: 1)
                        )
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .padding(.bottom, 24)
        }
    }

    private var bottomBar: some View {
        HStack {
            if currentPage > 0 {
                Button("上一步") {
                    withAnimation(Motion.resolve(Motion.sheetTransition, reduceMotion: reduceMotion)) {
                        currentPage = max(0, currentPage - 1)
                    }
                }
                .buttonStyle(.bordered)
            } else {
                Button("跳过") {
                    onFinish()
                }
                .foregroundStyle(palette.textTertiary)
            }

            Spacer()

            Button(isLastPage ? "开始使用" : "下一步") {
                if isLastPage {
                    onFinish()
                } else {
                    withAnimation(Motion.resolve(Motion.sheetTransition, reduceMotion: reduceMotion)) {
                        currentPage = min(Self.pages.count - 1, currentPage + 1)
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

#Preview {
    OnboardingView(onFinish: {})
}
