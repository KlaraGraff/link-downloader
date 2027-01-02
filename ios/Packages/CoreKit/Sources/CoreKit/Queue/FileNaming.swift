import Foundation

/// The user's file name rule, the same model as `FileNaming.kt` on Android. The app keeps its old names
/// (`标题 [清晰度]`) until the user picks fields; those are joined with `_` and missing ones are left out.
public struct FileNaming: Sendable, Equatable, Codable {
    public enum Field: String, Sendable, CaseIterable {
        case title, author, id, saved, published, quality, episode

        public var displayName: String {
            switch self {
            case .title: return "标题"
            case .author: return "作者"
            case .id: return "作品 ID"
            case .saved: return "保存日期"
            case .published: return "发布日期"
            case .quality: return "清晰度"
            case .episode: return "集号"
            }
        }
    }

    public let order: [Field]
    public let isLegacy: Bool

    public static let legacy = FileNaming(order: [.title, .quality], isLegacy: true)

    /// Repeated fields are dropped, and an empty list means the title alone.
    public init(_ order: [Field] = [.title]) {
        let unique = order.reduce(into: [Field]()) { if !$0.contains($1) { $0.append($1) } }
        self.init(order: unique.isEmpty ? [.title] : unique, isLegacy: false)
    }

    private init(order: [Field], isLegacy: Bool) {
        self.order = order
        self.isLegacy = isLegacy
    }

    // MARK: Storage

    public var encoded: String { isLegacy ? "legacy" : order.map(\.rawValue).joined(separator: ",") }

    /// Nothing saved yet keeps the old names. Unknown fields, for example from a newer version, are skipped.
    public init(encoded raw: String?) {
        if raw == nil || raw == "" || raw == "legacy" {
            self = .legacy
        } else {
            self.init((raw ?? "").split(separator: ",").compactMap { Field(rawValue: String($0)) })
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(encoded: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(encoded)
    }

    // MARK: Editing

    /// The last field that is on cannot be turned off.
    public func toggling(_ field: Field) -> FileNaming {
        if order == [field] { return self }
        return FileNaming(order.contains(field) ? order.filter { $0 != field } : order + [field])
    }

    public func moving(from source: IndexSet, to destination: Int) -> FileNaming {
        let moved = source.filter(order.indices.contains).map { order[$0] }
        guard !moved.isEmpty, (0...order.count).contains(destination) else { return self }
        var result = order.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        result.insert(contentsOf: moved, at: destination - source.filter { $0 < destination }.count)
        return result == order ? self : FileNaming(result)
    }

    public var sample: String {
        let facts = TaskNaming(rules: self, kind: .video, author: "小夏", workID: "12345", published: "20260520", episode: "第03集")
        return facts.baseName(title: "今天过得好舒服", tag: "1080P") + ".mp4"
    }
}

/// The rule and the facts for one download, fixed when it is added, so a later change of the setting or a
/// restart does not change its name. The day and the real quality are only known when the file is saved.
public struct TaskNaming: Sendable, Equatable, Codable {
    public var rules: FileNaming
    public var kind: MediaOptionKind
    public var author: String
    public var workID: String
    public var published: String
    public var episode: String

    public init(
        rules: FileNaming, kind: MediaOptionKind, author: String = "", workID: String = "",
        published: String = "", episode: String = ""
    ) {
        self.rules = rules
        self.kind = kind
        self.author = author
        self.workID = workID
        self.published = published
        self.episode = episode
    }

    /// Room for ` (2)`, `.zh-Hans-orig` or ` [封面]` and the extension below the limits of `NativeMediaSaver`.
    static let maxBytes = 180
    static let maxCharacters = 82

    /// - Parameter clean: `MediaSaver.safeFilename(_:maxLength:)`, so names follow the same character rules.
    public func baseName(
        title fullTitle: String, tag fullTag: String, range: TimeRangeSeconds? = nil, burned: Bool = false,
        today: Date = Date(), clean: (String, Int) -> String = { text, _ in text }
    ) -> String {
        // `safeFilename` answers "video" when nothing is left, which must not look like a real field.
        func part(_ raw: String) -> String {
            String(clean("x " + raw, 82).dropFirst()).trimmingCharacters(in: Self.edges)
        }
        // A clip's tag already carries its time, which is added from the range so that it stays without the quality.
        let tag = fullTag.components(separatedBy: "] [片段 ")[0]
        let suffix = (range.map { " [片段 \(Self.clock($0.start))-\(Self.clock($0.end))]" } ?? "") + (burned ? " [弹幕版]" : "")

        // `legacy` is saved under its own code path; here it only serves the example in the settings.
        if rules.isLegacy { return "\(part(fullTitle)) [\(tag)]" + suffix }

        let label = rules.order.contains(.episode) ? EpisodeLabel(episode) : nil
        let title = part(label?.removed(from: fullTitle) ?? fullTitle)
        var parts = rules.order.map { field -> (text: String, isFixed: Bool) in
            let fixed = ![.title, .author, .id].contains(field)
            switch field {
            case .title: return (title, fixed)
            case .author: return (part(author), fixed)
            case .id: return (part(workID), fixed)
            case .saved: return (Self.day(today), fixed)
            case .published: return (part(published), fixed)
            case .quality: return (kind == .video && tag != "默认" && tag != "动图" ? part(tag) : "", fixed)
            case .episode: return (label?.text ?? "", fixed)
            }
        }.filter { !$0.text.isEmpty }
        if parts.isEmpty { parts = [(title.isEmpty ? clean(fullTitle, 82) : title, false)] }

        // Shorten title, author and ID, the longest first, so that a date, number or quality stays whole.
        let joints = parts.count - 1
        parts = Self.fit(parts, room: Self.maxCharacters - suffix.count - joints) { $0.count }
        parts = Self.fit(parts, room: Self.maxBytes - suffix.utf8.count - joints) { $0.utf8.count }
        return parts.map(\.text).joined(separator: "_") + suffix
    }

    private static let edges = CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines)

    private typealias Part = (text: String, isFixed: Bool)

    private static func fit(_ parts: [Part], room: Int, size: (String) -> Int) -> [Part] {
        let free = parts.filter { !$0.isFixed }.map { size($0.text) }
        let left = room - parts.filter(\.isFixed).reduce(0) { $0 + size($1.text) }
        guard free.reduce(0, +) > left else { return parts }
        let cap = (1...max(1, left)).last { n in free.reduce(0) { $0 + min($1, n) } <= left } ?? 1
        return parts.map { part in
            guard !part.isFixed, size(part.text) > cap else { return part }
            var used = 0
            let kept = part.text.prefix { used += size(String($0)); return used <= cap }   // never splits a character
            return (String(kept).trimmingCharacters(in: edges), false)
        }.filter { !$0.text.isEmpty }
    }

    /// Same as `Clip.label` on Android: 83 → `1m23s`.
    private static func clock(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%dh%02dm%02ds", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%dm%02ds", s / 60, s % 60)
    }

    private static func day(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// `第03集`, `第03集 P02` or `P02`, as `collection.py` writes them. Anything else is not used.
private struct EpisodeLabel {
    let text: String

    init?(_ text: String) {
        guard text.range(of: "^(?:第[0-9]{2,9}集(?: P[0-9]{2,9})?|P[0-9]{2,9})$", options: .regularExpression) != nil,
              !text.contains("\n") else { return nil }
        self.text = text
    }

    /// Takes only this number out of the title and keeps its other numbers.
    func removed(from title: String) -> String {
        var result = title
        for piece in text.split(separator: " ") {
            let number = Int(piece.filter(\.isNumber)) ?? 0
            let pattern = piece.hasPrefix("P") ? "(?i)(?<![a-z0-9])P0*\(number)(?![a-z0-9])" : "第\\s*0*\(number)\\s*集"
            if let match = result.range(of: pattern, options: .regularExpression) {
                result.replaceSubrange(match, with: " ")
            }
        }
        return result == title ? title : result.trimmingCharacters(in: CharacterSet(charactersIn: " _-"))
    }
}
