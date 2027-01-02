import CoreKit
import Foundation

/// How rows of a list are named, as in the Android app.
enum EpisodeRows {
    static func title(of entry: EpisodeEntry, kind: String) -> String {
        let title = entry.title, episode = entry.extra.episode
        if !entry.groupTitle.isEmpty { return title }
        if kind == "分P", title.range(of: #"^P[0-9]+(?=\s|$)"#, options: .regularExpression) != nil { return title }
        if kind == "短剧", entry.episodeNumber <= 0 || episode.isEmpty { return title }
        if !episode.isEmpty { return heading(title, episode: episode) }
        return "\(entry.episodeNumber > 0 ? entry.episodeNumber : entry.index + 1). \(title)"
    }

    /// Puts the episode first, and takes the same one out of the title. Other numbers in the title stay.
    static func heading(_ title: String, episode: String) -> String {
        let form = #"^(?:第[0-9]{2,9}集(?: P[0-9]{2,9})?|P[0-9]{2,9})$"#
        guard !title.hasPrefix(episode + " "), episode.range(of: form, options: .regularExpression) != nil else { return title }
        var rest = title
        for part in episode.split(separator: " ") {
            let number = String(Int(part.filter(\.isNumber)) ?? 0)
            let pattern = part.hasPrefix("P") ? "(?i)(?<![a-z0-9])P0*\(number)(?![a-z0-9])" : #"第\s*0*\#(number)\s*集"#
            if let found = rest.range(of: pattern, options: .regularExpression) { rest.replaceSubrange(found, with: " ") }
        }
        if rest != title { rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: " _-")) }
        rest = rest.replacingOccurrences(of: " {2,}", with: " ", options: .regularExpression)
        return rest.isEmpty ? episode : "\(episode) \(rest)"
    }

    /// Which episodes have to be paid for: 第 6～73 集. Only their count when the site gives no numbers. Empty: none.
    static func paidPart(_ rows: [EpisodeEntry]) -> String {
        let paid = rows.filter(\.extra.isPaid).map(\.episodeNumber)
        guard !paid.isEmpty else { return "" }
        var spans: [ClosedRange<Int>] = []
        for number in Set(paid).sorted() {
            if let last = spans.last, number == last.upperBound + 1 {
                spans[spans.count - 1] = last.lowerBound...number
            } else {
                spans.append(number...number)
            }
        }
        if paid.contains(0) || spans.count > 4 { return "有 \(paid.count) 个" }
        let text = spans.map { $0.count > 1 ? "\($0.lowerBound)～\($0.upperBound)" : "\($0.lowerBound)" }
        return "第 \(text.joined(separator: "、")) 集"
    }
}

/// The list of a Kuaishou series that the user saved as a file.
enum KuaishouCatalogFile {
    static let maximumBytes = 4 * 1024 * 1024

    /// Nil: too long, not readable, or no text.
    static func text(of file: URL) async -> String? {
        await Task.detached(priority: .userInitiated) {
            let isScoped = file.startAccessingSecurityScopedResource()
            defer { if isScoped { file.stopAccessingSecurityScopedResource() } }
            guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else { return nil }
            return String(data: data, encoding: .utf8)
        }.value
    }
}
