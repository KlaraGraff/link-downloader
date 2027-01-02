import CoreKit
import Foundation

/// A card on screen that may get a star. Python decides whether its link may be kept (`ios_favorites.py`).
struct FavoriteCandidate: Hashable, Sendable {
    /// `sheet` and `source` belong to list cards: the key of the list and the part of it chosen on the card.
    struct Card: Hashable, Encodable, Sendable {
        var url: String
        var sheet = ""
        var source = ""
    }

    var card: Card
    var title: String
    var platform: String
    var uploader: String

    init(url: String, title: String, platform: String, uploader: String = "", sheet: String = "", source: String = "") {
        card = Card(url: url, sheet: sheet, source: source)
        self.title = title
        self.platform = platform
        self.uploader = uploader
    }
}

/// One request to upstream's `app/favorites.py`. Fields that are nil are left out.
struct FavoriteRequest: Encodable, Sendable {
    var op: String
    var url: String?
    var urls: [String]?
    var title: String?
    var platform: String?
    var uploader: String?
    var folder: Int?
    var name: String?
    var check: [FavoriteCandidate.Card]?
}

struct FavoriteLink: Identifiable, Hashable, Decodable, Sendable {
    let url: String
    let title: String
    let platform: String
    let uploader: String
    let folder: Int
    let at: Double
    let cached: Bool

    var id: String { url }
}

struct FavoriteFolder: Identifiable, Hashable, Decodable, Sendable {
    static let none = FavoriteFolder(id: 0, name: "未分类")

    let id: Int
    let name: String
}

enum FavoriteOrder: String, CaseIterable, Identifiable, Sendable {
    case recent = "最近收藏"
    case oldest = "最早收藏"
    case title = "按标题"
    case platform = "按平台"

    var id: Self { self }
}

/// Everything in the favourites file. Separate from History: clearing History leaves it alone.
struct FavoriteBook: Equatable, Sendable, Decodable {
    /// Starts with 「未分类」.
    let folders: [FavoriteFolder]
    /// Newest first.
    let items: [FavoriteLink]
    /// Size of the kept parse results.
    let bytes: Int64
    let counts: [Int: Int]

    private enum CodingKeys: CodingKey { case folders, items, bytes }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        folders = [.none] + (try values.decode([FavoriteFolder].self, forKey: .folders))
        items = try values.decode([FavoriteLink].self, forKey: .items)
        bytes = try values.decode(Int64.self, forKey: .bytes)
        counts = items.reduce(into: [:]) { $0[$1.folder, default: 0] += 1 }
    }

    func folderName(_ id: Int) -> String {
        folders.first { $0.id == id }?.name ?? FavoriteFolder.none.name
    }

    /// `folder` nil means all of them.
    func filtered(folder: Int?, search: String, order: FavoriteOrder) -> [FavoriteLink] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ text: String) -> Bool { text.range(of: query, options: .caseInsensitive) != nil }
        let named = Set(folders.filter { matches($0.name) }.map(\.id))
        let rows = items.filter { item in
            (folder == nil || item.folder == folder)
                && (query.isEmpty || named.contains(item.folder)
                    || [item.title, item.platform, item.uploader, item.url].contains(where: matches))
        }
        switch order {
        case .recent: return rows
        case .oldest: return rows.reversed()
        case .title: return rows.sorted { $0.title.caseInsensitiveCompare($1.title) == .orderedAscending }
        case .platform: return rows.sorted { $0.platform.caseInsensitiveCompare($1.platform) == .orderedAscending }
        }
    }

    func isValidFolderName(_ raw: String, renaming current: Int? = nil) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.unicodeScalars.count <= 40 && name != "全部" && name != FavoriteFolder.none.name
            && !folders.contains { $0.id != current && $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    static func isValidTitle(_ raw: String) -> Bool {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && title.unicodeScalars.count <= 200
    }
}

struct FavoriteReply: Decodable, Sendable {
    let error: String?
    let book: FavoriteBook?
    /// For each card asked about: the address to keep (empty: no star) and the one already kept (empty: none).
    let checked: [[String]]?

    private enum CodingKeys: CodingKey { case error, items, checked }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        checked = try values.decodeIfPresent([[String]].self, forKey: .checked)
        book = values.contains(.items) ? try FavoriteBook(from: decoder) : nil
    }
}

protocol FavoritesService: Sendable {
    func run(_ request: FavoriteRequest) async throws -> FavoriteReply
}

/// Calls `favorites` in `ios_favorites.py`. The JSON work stays off the main thread.
struct PythonFavoritesService: FavoritesService {
    private struct Envelope: Decodable {
        let data: FavoriteReply
    }

    let runtime: any PythonRuntime

    func run(_ request: FavoriteRequest) async throws -> FavoriteReply {
        let args = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        let raw = try await runtime.call(function: "favorites", argsJSON: args)
        return try JSONDecoder().decode(Envelope.self, from: Data(raw.utf8)).data
    }
}
