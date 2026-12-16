import CoreKit
import SwiftUI

/// Native SwiftUI release summary view rendering platform-filtered `AppReleaseInfo.sections`
/// with `AttributedString` inline markdown, locale-formatted publish date, and raw `notes`
/// fallback only when `sections` is empty.
struct AppReleaseNotesView: View {
    let release: AppReleaseInfo
    let linkTitle: String
    let linkFont: Font
    let fallbackURL: URL

    @Environment(\.palette) private var palette
    @Environment(\.locale) private var locale

    init(
        release: AppReleaseInfo,
        linkTitle: String,
        linkFont: Font = .subheadline.weight(.medium),
        fallbackURL: URL = AppReleaseInfo.defaultReleasesURL
    ) {
        self.release = release
        self.linkTitle = linkTitle
        self.linkFont = linkFont
        self.fallbackURL = fallbackURL
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("发现新版本 \(AppVersionFormatter.displayVersion(release.version))")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Spacer()
                if let published = release.formattedPublishedDate(locale: locale) {
                    Text(published)
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                }
            }

            if !release.sections.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(release.sections.enumerated()), id: \.offset) { _, section in
                        VStack(alignment: .leading, spacing: 3) {
                            if !section.title.isEmpty {
                                Text(section.title)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(palette.text)
                            }
                            ForEach(Array(section.items.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("•")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(palette.textTertiary)
                                    Text(Self.inlineMarkdown(item))
                                        .font(.footnote)
                                        .foregroundStyle(palette.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
            } else {
                let fallbackNotes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fallbackNotes.isEmpty {
                    Text(Self.inlineMarkdown(fallbackNotes))
                        .font(.footnote)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Link(destination: release.pageURL ?? fallbackURL) {
                Label(linkTitle, systemImage: "arrow.up.right.square")
                    .font(linkFont)
            }
        }
        .padding(.vertical, 4)
    }

    static func inlineMarkdown(_ raw: String) -> AttributedString {
        if let rendered = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return rendered
        }
        return AttributedString(raw)
    }
}
