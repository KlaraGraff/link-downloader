import Foundation

/// Where a list that is read page by page goes on. Python made it and gets it back unchanged.
public struct EpisodeCursor: Sendable, Equatable {
    /// 0: there is no next page. 1: the first page could not be read.
    public let next: Int
    public let total: Int
    public let numbered: Int
    public let offset: Int
    public let note: String
    /// The page that asks for a human check.
    public let verifyURL: String
    public let pausesQuickSearch: Bool
    let json: String

    init?(_ raw: Any?) {
        guard let raw = raw as? [String: Any], let json = EpisodeListJSON.text(raw) else { return nil }
        next = PythonBridgeJSON.intValue(raw["next"]) ?? 0
        total = PythonBridgeJSON.intValue(raw["total"]) ?? 0
        numbered = PythonBridgeJSON.intValue(raw["numbered"]) ?? 0
        offset = PythonBridgeJSON.intValue(raw["offset"]) ?? 0
        note = raw["note"] as? String ?? ""
        verifyURL = raw["verify"] as? String ?? ""
        pausesQuickSearch = PythonBridgeJSON.boolValue(raw["quick_pause"]) ?? false
        self.json = json
    }

    public init?(json: String) { self.init(EpisodeListJSON.value(json)) }

    /// After a human check the old web page is gone, so the list cannot go on from here.
    public func verified(note: String) -> EpisodeCursor? {
        var raw = EpisodeListJSON.value(json) as? [String: Any] ?? [:]
        raw["verify"] = nil
        raw["note"] = note
        return EpisodeCursor(raw)
    }
}

/// What lists add to `PlaylistSheet`. It lives only as long as the app runs.
public struct PlaylistExtra: Sendable, Equatable {
    public var note = ""
    public var avatar = ""
    /// The user's own favourites. They are not kept after the page is closed.
    public var isPrivate = false
    public var isLocalCatalog = false
    public var cursor: EpisodeCursor?

    public init() {}

    init(_ raw: [String: Any]) {
        note = raw["note"] as? String ?? ""
        avatar = raw["avatar"] as? String ?? ""
        isPrivate = PythonBridgeJSON.boolValue(raw["private"]) ?? false
        isLocalCatalog = PythonBridgeJSON.boolValue(raw["local_catalog"]) ?? false
        cursor = EpisodeCursor(raw["posts"])
    }
}

extension EpisodeExtra {
    init(_ raw: [String: Any]) {
        workID = raw["id"] as? String ?? ""
        subtitle = raw["subtitle"] as? String ?? ""
        thumbnail = raw["thumbnail"] as? String ?? ""
        date = raw["date"] as? String ?? ""
        episode = raw["episode"] as? String ?? ""
        isImage = PythonBridgeJSON.boolValue(raw["image"]) ?? false
        isPaid = PythonBridgeJSON.boolValue(raw["paid"]) ?? false
        isMetadataOnly = PythonBridgeJSON.boolValue(raw["metadata_only"]) ?? false
    }
}

/// One answer: a newly chosen source, or the next page of the current one.
public struct EpisodeListPage: Sendable {
    public var entries: [EpisodeEntry] = []
    public var cursor: EpisodeCursor?
    public var note = ""
    /// Sources found on the way. They count only after `acceptSources`.
    var sourcesJSON = ""
    var json = ""
    public var hasSources: Bool { !sourcesJSON.isEmpty }

    public init(entries: [EpisodeEntry] = [], cursor: EpisodeCursor? = nil, note: String = "") {
        self.entries = entries
        self.cursor = cursor
        self.note = note
    }

    init(_ raw: [String: Any], offset: Int = 0) {
        entries = PythonParseService.decodeEpisodes(raw["entries"] as? [[String: Any]] ?? [], offset: offset)
        note = raw["note"] as? String ?? ""
        var posts = raw["posts"] as? [String: Any]
        let found = (raw["resolved"] ?? posts?.removeValue(forKey: "sources")) as? [Any] ?? []
        cursor = EpisodeCursor(posts)
        sourcesJSON = found.isEmpty ? "" : EpisodeListJSON.text(found) ?? ""
        json = EpisodeListJSON.text(raw) ?? ""
    }
}

public struct EpisodeListError: LocalizedError, Equatable {
    public let message: String
    /// The login that the private list belongs to is gone: nothing of it may stay on screen.
    public let loginChanged: Bool
    public var errorDescription: String? { message }

    public init(message: String, loginChanged: Bool = false) {
        self.message = message
        self.loginChanged = loginChanged
    }
}

/// Lists that are read page by page, as in the Android app.
public protocol EpisodeListReading: Sendable {
    func openSource(key: String, source: String) async throws -> EpisodeListPage
    func nextPage(key: String, source: String, cursor: EpisodeCursor, seen: [EpisodeEntry]) async throws -> EpisodeListPage
    /// Keeps the sources found with `page` and returns all of them. Empty: nothing new.
    func acceptSources(key: String, source: String, page: EpisodeListPage) async throws -> [EpisodeSource]
    /// Keeps `page` for the next time that this series is opened. False: another page came first.
    func acceptSeriesPage(key: String, source: String, previous: Int, page: EpisodeListPage) async throws -> Bool
    func douyinFavorites() async throws -> PlaylistSheet
    func verifyDouyinFavorites(key: String) async throws
    func importKuaishouCatalog(text: String) async throws -> PlaylistSheet
    /// The user passed the check on `page`. Only visitor cookies are used, only in memory.
    func humanCheckDone(site: String, cookiesByDomain: [String: [String: String]], page: String) async throws
}

/// A service with plain lists only needs `collectionSwitch`.
public extension ParseService {
    func openSource(key: String, source: String) async throws -> EpisodeListPage {
        EpisodeListPage(entries: try await collectionSwitch(key: key, source: source))
    }

    func nextPage(key: String, source: String, cursor: EpisodeCursor, seen: [EpisodeEntry]) async throws -> EpisodeListPage {
        EpisodeListPage()
    }

    func acceptSources(key: String, source: String, page: EpisodeListPage) async throws -> [EpisodeSource] { [] }
    func acceptSeriesPage(key: String, source: String, previous: Int, page: EpisodeListPage) async throws -> Bool { true }
    func douyinFavorites() async throws -> PlaylistSheet { throw EpisodeListError(message: "读取抖音收藏夹失败，请重试") }
    func verifyDouyinFavorites(key: String) async throws {}
    func importKuaishouCatalog(text: String) async throws -> PlaylistSheet { throw EpisodeListError(message: "无法读取快手选集清单") }
    func humanCheckDone(site: String, cookiesByDomain: [String: [String: String]], page: String) async throws {}
}

public extension PythonParseService {
    func openSource(key: String, source: String) async throws -> EpisodeListPage {
        EpisodeListPage(try await list(PythonBridgeFunction.collectionSwitch, ["key": key, "source": source]))
    }

    func nextPage(key: String, source: String, cursor: EpisodeCursor, seen: [EpisodeEntry]) async throws -> EpisodeListPage {
        let raw = try await list(PythonBridgeFunction.collectionMore, [
            "key": key, "source": source, "cursor": EpisodeListJSON.value(cursor.json) ?? [:], "seen": seen.map(\.seenKey),
        ])
        return EpisodeListPage(raw, offset: seen.count)
    }

    func acceptSources(key: String, source: String, page: EpisodeListPage) async throws -> [EpisodeSource] {
        let raw = try await list(PythonBridgeFunction.acceptSources, [
            "key": key, "source": source, "items": EpisodeListJSON.value(page.sourcesJSON) ?? [],
        ])
        return Self.decodePlaylist(raw, fallbackKey: key).sources
    }

    func acceptSeriesPage(key: String, source: String, previous: Int, page: EpisodeListPage) async throws -> Bool {
        let raw = try await list(PythonBridgeFunction.acceptSeriesPage, [
            "key": key, "source": source, "previous": previous, "page": EpisodeListJSON.value(page.json) ?? [:],
        ])
        return PythonBridgeJSON.boolValue(raw["accepted"]) ?? false
    }

    func douyinFavorites() async throws -> PlaylistSheet { try await playlist(PythonBridgeFunction.douyinFavorites, [:]) }

    func verifyDouyinFavorites(key: String) async throws {
        let raw = try await list(PythonBridgeFunction.verifyDouyinFavorites, ["key": key])
        guard PythonBridgeJSON.boolValue(raw["ok"]) == true else {
            throw EpisodeListError(message: "抖音登录已变化，请重新打开收藏夹", loginChanged: true)
        }
    }

    func importKuaishouCatalog(text: String) async throws -> PlaylistSheet {
        try await playlist(PythonBridgeFunction.importKuaishouCatalog, ["text": text])
    }

    func humanCheckDone(site: String, cookiesByDomain: [String: [String: String]], page: String) async throws {
        _ = try await list(PythonBridgeFunction.humanCheckDone, ["site": site, "cookies": cookiesByDomain, "page": page])
    }

    private func playlist(_ function: String, _ arguments: [String: Any]) async throws -> PlaylistSheet {
        guard let raw = try await list(function, arguments)["playlist"] as? [String: Any] else {
            throw PythonBridgeError.decodingFailed("\(function): missing playlist object")
        }
        return ownedPlaylist(raw, fallbackKey: "")
    }

    private func list(_ function: String, _ arguments: [String: Any]) async throws -> [String: Any] {
        let raw = try await runtime.call(function: function, argsJSON: PythonBridgeJSON.encode(arguments))
        let answer = try PythonBridgeJSON.unwrapDictionary(raw, function: function)
        if let error = answer["error"] as? String {
            throw EpisodeListError(message: error.isEmpty ? "读取失败，请重试" : error,
                                   loginChanged: PythonBridgeJSON.boolValue(answer["login_changed"]) ?? false)
        }
        return answer
    }
}

enum EpisodeListJSON {
    static func text(_ value: Any) -> String? {
        (try? JSONSerialization.data(withJSONObject: value)).map { String(decoding: $0, as: UTF8.self) }
    }

    static func value(_ text: String) -> Any? { try? JSONSerialization.jsonObject(with: Data(text.utf8)) }
}
