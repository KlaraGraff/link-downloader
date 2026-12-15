import SwiftUI

/// Terms of use & disclaimer copy, bundled Markdown loader, and lightweight block parser
/// for the Apple builds (`使用文档/Apple版使用条款与免责声明.md`).
enum TermsDisclaimerContent {
    static let githubURL = URL(
        string: "https://github.com/KlaraGraff/link-downloader/blob/apple/%E4%BD%BF%E7%94%A8%E6%96%87%E6%A1%A3/Apple%E7%89%88%E4%BD%BF%E7%94%A8%E6%9D%A1%E6%AC%BE%E4%B8%8E%E5%85%8D%E8%B4%A3%E5%A3%B0%E6%98%8E.md"
    )!

    static let fullLinkTitle = "完整的使用条款与免责声明"

    /// 5-line Chinese summary shown directly on the iOS About / Licenses pages.
    static let summaryLines: [String] = [
        "仅限合法个人用途：仅可下载本人依法享有权利、获权利人明确授权，或法律允许的少量个人学习/研究内容。",
        "严禁侵权传播、绕过 DRM/付费墙/会员或地区限制、批量抓取爬虫、侵犯他人隐私及下载传播违法内容。",
        "本软件仅作为工具，不提供或存储第三方内容，使用产生的一切法律责任由用户自行承担。",
        "软件按「现状」免费提供，不提供任何担保；下载、安装或使用即表示同意本条款。",
        "iOS 版仅提供未签名安装包（IPA），需用户自行签名安装，相关风险与后果自负。"
    ]

    enum MarkdownBlock: Equatable, Identifiable {
        case title(id: Int, text: String)
        case heading(id: Int, text: String)
        case bullet(id: Int, text: String)
        case numbered(id: Int, index: String, text: String)
        case paragraph(id: Int, text: String)
        case divider(id: Int)

        var id: Int {
            switch self {
            case .title(let id, _),
                 .heading(let id, _),
                 .bullet(let id, _),
                 .numbered(let id, _, _),
                 .paragraph(let id, _),
                 .divider(let id):
                return id
            }
        }
    }

    static func loadBundledMarkdown(bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: "Apple-Terms-and-Disclaimer", withExtension: "md") else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    static func resolveRelativeLinks(_ text: String) -> String {
        text
            .replacingOccurrences(
                of: "(../README.md#使用条款与免责声明)",
                with: "(https://github.com/KlaraGraff/link-downloader/blob/apple/README.md#%E4%BD%BF%E7%94%A8%E6%9D%A1%E6%AC%BE%E4%B8%8E%E5%85%8D%E8%B4%A3%E5%A3%B0%E6%98%8E)"
            )
            .replacingOccurrences(
                of: "(../LICENSE)",
                with: "(https://github.com/KlaraGraff/link-downloader/blob/apple/LICENSE)"
            )
    }

    static func inlineAttributed(_ raw: String) -> AttributedString {
        let resolved = resolveRelativeLinks(raw)
        if let rendered = try? AttributedString(
            markdown: resolved,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return rendered
        }
        return AttributedString(raw)
    }

    static func parseBlocks(_ markdown: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var nextID = 0

        for rawLine in markdown.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            defer { nextID += 1 }
            if line == "---" {
                blocks.append(.divider(id: nextID))
            } else if line.hasPrefix("## ") {
                blocks.append(.heading(id: nextID, text: String(line.dropFirst(3))))
            } else if line.hasPrefix("# ") {
                blocks.append(.title(id: nextID, text: String(line.dropFirst(2))))
            } else if line.hasPrefix("- ") {
                blocks.append(.bullet(id: nextID, text: String(line.dropFirst(2))))
            } else if let dotRange = line.range(of: ". "),
                      !line[..<dotRange.lowerBound].isEmpty,
                      line[..<dotRange.lowerBound].allSatisfy(\.isNumber) {
                let idx = String(line[..<dotRange.lowerBound])
                let body = String(line[dotRange.upperBound...])
                blocks.append(.numbered(id: nextID, index: idx, text: body))
            } else {
                blocks.append(.paragraph(id: nextID, text: line))
            }
        }
        return blocks
    }
}

/// Reusable native summary block + link to the full terms page, embedded in Settings & Licenses.
struct TermsSummaryBlockView: View {
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(TermsDisclaimerContent.summaryLines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: 6) {
                    Text("·")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(palette.textTertiary)
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 4)

        NavigationLink {
            TermsDisclaimerView()
        } label: {
            Label(TermsDisclaimerContent.fullLinkTitle, systemImage: "doc.text")
        }
    }
}

/// Native pushed view rendering the bundled `使用文档/Apple版使用条款与免责声明.md` with `AttributedString`.
struct TermsDisclaimerView: View {
    @Environment(\.palette) private var palette
    @State private var blocks: [TermsDisclaimerContent.MarkdownBlock] = []
    @State private var didLoad = false

    var body: some View {
        List {
            if !didLoad {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在加载条款全文…")
                            .font(.subheadline)
                            .foregroundStyle(palette.textTertiary)
                    }
                    .padding(.vertical, 6)
                }
            } else if blocks.isEmpty {
                Section("使用条款与免责声明摘要") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(TermsDisclaimerContent.summaryLines.enumerated()), id: \.offset) { _, line in
                            Text("· \(line)")
                                .font(.footnote)
                                .foregroundStyle(palette.textSecondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            } else {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(blocks) { block in
                            blockView(block)
                        }
                    }
                    .textSelection(.enabled)
                    .tint(palette.accent)
                    .padding(.vertical, 6)
                }
            }

            Section("在线原文") {
                Link(destination: TermsDisclaimerContent.githubURL) {
                    Label("在 GitHub 查看完整条款", systemImage: "arrow.up.right.square")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("使用条款与免责声明")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Link(destination: TermsDisclaimerContent.githubURL) {
                    Image(systemName: "safari")
                }
                .accessibilityLabel("在浏览器中打开完整条款")
            }
        }
        .task {
            guard !didLoad else { return }
            let parsed = await Task.detached(priority: .utility) { () -> [TermsDisclaimerContent.MarkdownBlock] in
                guard let md = TermsDisclaimerContent.loadBundledMarkdown() else {
                    return []
                }
                return TermsDisclaimerContent.parseBlocks(md)
            }.value
            blocks = parsed
            didLoad = true
        }
    }

    @ViewBuilder
    private func blockView(_ block: TermsDisclaimerContent.MarkdownBlock) -> some View {
        switch block {
        case .title(_, let text):
            Text(text)
                .font(.title3.weight(.semibold))
                .foregroundStyle(palette.text)
                .padding(.top, 4)
        case .heading(_, let text):
            Text(text)
                .font(.headline)
                .foregroundStyle(palette.text)
                .padding(.top, 8)
        case .bullet(_, let text):
            HStack(alignment: .top, spacing: 6) {
                Text("•")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textTertiary)
                Text(TermsDisclaimerContent.inlineAttributed(text))
                    .font(.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .numbered(_, let index, let text):
            HStack(alignment: .top, spacing: 6) {
                Text("\(index).")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(palette.textTertiary)
                Text(TermsDisclaimerContent.inlineAttributed(text))
                    .font(.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .paragraph(_, let text):
            Text(TermsDisclaimerContent.inlineAttributed(text))
                .font(.subheadline)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        case .divider:
            Divider()
                .padding(.vertical, 6)
        }
    }
}

#Preview {
    NavigationStack {
        TermsDisclaimerView()
    }
}
