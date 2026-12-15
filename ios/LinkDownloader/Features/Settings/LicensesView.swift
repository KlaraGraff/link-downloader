import SwiftUI

/// Open-source licenses & GPL-3.0 unofficial fork attribution page (PLAN.md §11 / §14 / WO-07).
struct LicensesView: View {
    @Environment(\.palette) private var palette
    @State private var bundledOFLText: String?

    struct LicenseEntry: Identifiable, Hashable {
        let name: String
        let license: String
        let version: String
        let url: URL
        let usage: String

        var id: String { name }
    }

    static let dependencies: [LicenseEntry] = [
        LicenseEntry(
            name: "CPython 3.13",
            license: "PSF-2.0",
            version: "3.13.x (PEP 730 iOS)",
            url: URL(string: "https://github.com/python/cpython")!,
            usage: "嵌入式 Python 3.13 运行时，与电脑版、安卓版共用解析和下载核心代码。"
        ),
        LicenseEntry(
            name: "Python-Apple-support (BeeWare)",
            license: "MIT",
            version: "3.13-b19",
            url: URL(string: "https://github.com/beeware/Python-Apple-support")!,
            usage: "提供真机与模拟器通用 Python.xcframework（内含 CPython、OpenSSL、libffi、xz、bzip2、mpdecimal 及其各自许可）。"
        ),
        LicenseEntry(
            name: "yt-dlp",
            license: "Unlicense",
            version: "2026.12.12",
            url: URL(string: "https://github.com/yt-dlp/yt-dlp")!,
            usage: "视频与图文站点解析核心，支持上千个网站。"
        ),
        LicenseEntry(
            name: "yt-dlp-ejs",
            license: "Unlicense",
            version: "0.9.0",
            url: URL(string: "https://github.com/yt-dlp/ejs")!,
            usage: "与 yt-dlp 配套的 YouTube JavaScript 验证求解脚本。"
        ),
        LicenseEntry(
            name: "requests",
            license: "Apache-2.0",
            version: "2.34.x",
            url: URL(string: "https://github.com/psf/requests")!,
            usage: "Python HTTP 客户端，用于站点接口请求、登录校验与下载。"
        ),
        LicenseEntry(
            name: "urllib3",
            license: "MIT",
            version: "2.x",
            url: URL(string: "https://github.com/urllib3/urllib3")!,
            usage: "底层 HTTP 连接池与 TLS 传输支持。"
        ),
        LicenseEntry(
            name: "idna",
            license: "BSD-3-Clause",
            version: "3.x",
            url: URL(string: "https://github.com/kjd/idna")!,
            usage: "国际化域名编码解析支持。"
        ),
        LicenseEntry(
            name: "charset-normalizer",
            license: "MIT",
            version: "3.x",
            url: URL(string: "https://github.com/jawah/charset_normalizer")!,
            usage: "网页与响应文本字符集检测。"
        ),
        LicenseEntry(
            name: "certifi",
            license: "MPL-2.0",
            version: "2026.x",
            url: URL(string: "https://github.com/certifi/python-certifi")!,
            usage: "Python HTTPS 请求使用的根证书包。"
        ),
        LicenseEntry(
            name: "segno",
            license: "BSD-3-Clause",
            version: "1.6.x",
            url: URL(string: "https://github.com/heuer/segno")!,
            usage: "纯 Python 二维码生成库，用于生成 B站电视端登录二维码。"
        ),
        LicenseEntry(
            name: "gomobile (golang.org/x/mobile)",
            license: "BSD-3-Clause",
            version: "2026-12",
            url: URL(string: "https://github.com/golang/mobile")!,
            usage: "Go 移动端绑定工具，将网盘 / 磁力 / Telegram 引擎编为同进程 Pan.xcframework。"
        ),
        LicenseEntry(
            name: "mediacommon",
            license: "MIT",
            version: "v2.10.1",
            url: URL(string: "https://github.com/bluenviron/mediacommon")!,
            usage: "纯 Go MPEG-TS 读取与 MP4 封装（依赖 go-astits MIT、abema/go-mp4 MIT），用于将 HLS TS 无损转为 MP4。"
        ),
        LicenseEntry(
            name: "GRDB.swift",
            license: "MIT",
            version: "v7.12.1",
            url: URL(string: "https://github.com/groue/GRDB.swift")!,
            usage: "Swift 端 WAL SQLite 持久化层，用于下载队列任务与后台分块记账。"
        ),
        LicenseEntry(
            name: "Nuke & NukeUI",
            license: "MIT",
            version: "14.0.0",
            url: URL(string: "https://github.com/kean/Nuke")!,
            usage: "封面图异步解码、按显示尺寸缩放、预取与磁盘缓存。"
        ),
        LicenseEntry(
            name: "XcodeGen",
            license: "MIT",
            version: "2.49.1",
            url: URL(string: "https://github.com/yonaskolb/XcodeGen")!,
            usage: "声明式 Xcode 工程文件生成工具（开发构建依赖）。"
        ),
        LicenseEntry(
            name: "VDSerif / VDSans 字体",
            license: "SIL OFL 1.1",
            version: "Bundled",
            url: URL(string: "https://openfontlicense.org/")!,
            usage: "复用的应用内衬线与无衬线界面字体。"
        )
    ]

    var body: some View {
        List {
            Section("GPL-3.0 与非官方声明") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("链接解析下载器（iOS 非官方移植版）")
                        .font(.headline)
                        .foregroundStyle(palette.text)

                    Text("本软件基于 GPL-3.0 开源协议分发，是 KlaraGraff/link-downloader 的非官方 iOS 移植分支。")
                        .font(.subheadline)
                        .foregroundStyle(palette.textSecondary)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("原作者署名：")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(palette.text)
                        Text("· MoyerZhang-Claude/link-downloader（核心与 Windows / Android 原版）")
                        Text("· look00002a-web（macOS 移植贡献）")
                    }
                    .font(.footnote)
                    .foregroundStyle(palette.textSecondary)

                    Text("重要提示：原作者明确不接受 iOS PR 且不提供 iOS 技术支持；任何 iOS 问题请仅在当前非官方 fork 内反馈，切勿打扰原作者。")
                        .font(.footnote)
                        .foregroundStyle(palette.warning)
                }
                .padding(.vertical, 4)

                Link(destination: URL(string: "https://github.com/KlaraGraff/link-downloader")!) {
                    Label("本分支源码仓库（KlaraGraff/link-downloader）", systemImage: "chevron.left.forwardslash.chevron.right")
                }

                Link(destination: URL(string: "https://github.com/MoyerZhang-Claude/link-downloader")!) {
                    Label("上游原版仓库（MoyerZhang-Claude/link-downloader）", systemImage: "arrow.up.right.square")
                }

                Link(destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!) {
                    Label("GNU General Public License v3.0 全文", systemImage: "doc.text")
                }
            }

            Section("使用条款与免责声明") {
                TermsSummaryBlockView()
            }

            Section {
                ForEach(Self.dependencies) { entry in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(entry.usage)
                                .font(.footnote)
                                .foregroundStyle(palette.textSecondary)

                            HStack {
                                Text("版本：\(entry.version)")
                                    .font(.caption)
                                    .foregroundStyle(palette.textTertiary)
                                Spacer()
                                Link("项目主页", destination: entry.url)
                                    .font(.caption.weight(.medium))
                            }
                        }
                        .padding(.vertical, 4)
                    } label: {
                        HStack {
                            Text(entry.name)
                                .foregroundStyle(palette.text)
                            Spacer()
                            Text(entry.license)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.accent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(palette.tintAccent, in: Capsule())
                        }
                    }
                }
            } header: {
                Text("第三方开源组件许可（\(Self.dependencies.count)）")
            } footer: {
                Text("所有第三方组件均采用与 GPL-3.0 兼容的开源许可证（MIT、BSD-3、Apache-2.0、PSF-2.0、Unlicense、MPL-2.0、OFL-1.1）。")
            }

            if let ofl = bundledOFLText, !ofl.isEmpty {
                Section("字体许可全文（fonts-OFL.txt）") {
                    DisclosureGroup("查看 SIL Open Font License 1.1") {
                        Text(ofl)
                            .font(.caption2.monospaced())
                            .foregroundStyle(palette.textTertiary)
                            .textSelection(.enabled)
                            .padding(.vertical, 4)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("开源许可与声明")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if bundledOFLText == nil {
                bundledOFLText = await Task.detached(priority: .utility) {
                    guard let url = Bundle.main.url(forResource: "fonts-OFL", withExtension: "txt") else {
                        return nil as String?
                    }
                    return try? String(contentsOf: url, encoding: .utf8)
                }.value
            }
        }
    }
}

#Preview {
    NavigationStack {
        LicensesView()
    }
}
