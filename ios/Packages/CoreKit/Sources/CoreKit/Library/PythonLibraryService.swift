import Foundation

/// Bridges `Library` protocol methods to Python `history.db` via `PythonRuntime`
/// (`history_*`, `parse_*`, `section_*` in `android_bridge.py` / `ios_bridge.py`, PLAN.md §15.1 & §15.4).
public actor PythonLibraryService: Library {
    private let runtime: any PythonRuntime
    private let paths: StoragePaths

    public init(runtime: any PythonRuntime, paths: StoragePaths = .live()) {
        self.runtime = runtime
        self.paths = paths
    }

    // MARK: - Download History

    public func recentDownloads(limit: Int) async -> [HistoryItem] {
        let all = await searchHistory(query: "", sectionID: nil)
        guard limit >= 0 else { return [] }
        return Array(all.prefix(limit))
    }

    public func searchHistory(query: String, sectionID: Int64?) async -> [HistoryItem] {
        let args: [String: Any] = [
            "search": query,
            "section": sectionID ?? -1
        ]
        guard let raw = try? await callBridge(PythonBridgeFunction.historyList, args: args),
              let list = try? BridgeJSONCodec.decodePayload([RawHistoryItem].self, from: raw) else {
            return []
        }
        return list.map { $0.toDomain(paths: paths) }
    }

    public func recordDownload(
        mediaKey: String,
        optionIndex: Int,
        savedURI: String,
        sizeBytes: Int64,
        qualitySuffix: String,
        outputs: [SavedOutput]?
    ) async throws {
        var args: [String: Any] = [
            "key": mediaKey,
            "index": optionIndex,
            "uri": savedURI,
            "size": sizeBytes,
            "suffix": qualitySuffix
        ]
        if let outputs { args["outputs"] = String(decoding: try JSONEncoder().encode(outputs), as: UTF8.self) }
        let raw = try await callBridge(PythonBridgeFunction.historyAdd, args: args)
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    public func historyDetails(id: Int64, mediaInfoJSON: String, locationLabel: String) async throws -> [HistoryDetailRow] {
        let args: [String: Any] = [
            "row_id": id,
            "media_json": mediaInfoJSON,
            "where": locationLabel
        ]
        let raw = try await callBridge(PythonBridgeFunction.historyDetails, args: args)
        let matrix = try BridgeJSONCodec.decodePayload([[String]].self, from: raw)
        return matrix.compactMap { row -> HistoryDetailRow? in
            guard row.count >= 2 else { return nil }
            let kind = row.count >= 3 ? row[2] : ""
            return HistoryDetailRow(label: row[0], value: row[1], kind: kind)
        }
    }

    public func historyOutputs(ids: [Int64]) async throws -> [Int64: [SavedOutput]] {
        struct Row: Decodable {
            let id: Int64
            let outputs: [SavedOutput]?

            enum CodingKeys: CodingKey { case id, outputs }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                id = try values.decode(Int64.self, forKey: .id)
                // A list this version can't read counts as unknown.
                outputs = try? values.decode([SavedOutput].self, forKey: .outputs)
            }
        }
        let raw = try await callBridge(PythonBridgeFunction.historyOutputs, args: ["ids": ids])
        let rows = try BridgeJSONCodec.decodePayload([Row].self, from: raw)
        return Dictionary(rows.compactMap { row in row.outputs.map { (row.id, $0) } }, uniquingKeysWith: { $1 })
    }

    public func renameHistory(id: Int64, title: String) async throws {
        let raw = try await callBridge(PythonBridgeFunction.historyRename, args: [
            "row_id": id,
            "title": title
        ])
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    public func moveHistory(id: Int64, sectionID: Int64?) async throws {
        let raw = try await callBridge(PythonBridgeFunction.historyMove, args: [
            "row_id": id,
            "section_id": sectionID ?? -1
        ])
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    public func deleteHistory(id: Int64) async throws {
        let raw = try await callBridge(PythonBridgeFunction.historyDelete, args: [
            "row_id": id
        ])
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    public func clearHistory() async throws {
        let raw = try await callBridge(PythonBridgeFunction.historyClear, args: [:])
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    // MARK: - Parse Records

    public func addParseRecord(
        kind: SectionKind,
        parseKey: String,
        title: String,
        platform: String,
        uploader: String,
        sourceURL: String,
        summaryInfo: String,
        count: Int,
        sizeBytes: Int64
    ) async throws -> Int64 {
        let raw = try await callBridge(PythonBridgeFunction.parseAdd, args: [
            "kind": kind.rawValue,
            "pkey": parseKey,
            "title": title,
            "platform": platform,
            "uploader": uploader,
            "url": sourceURL,
            "info": summaryInfo,
            "count": count,
            "size": sizeBytes
        ])
        return try BridgeJSONCodec.decodeID(from: raw)
    }

    public func listParseRecords(
        query: String,
        kind: SectionKind?,
        sectionID: Int64?,
        limit: Int
    ) async -> [ParseRecord] {
        let args: [String: Any] = [
            "search": query,
            "kind": kind?.rawValue ?? "",
            "section": sectionID ?? -1,
            "limit": limit
        ]
        guard let raw = try? await callBridge(PythonBridgeFunction.parseList, args: args),
              let list = try? BridgeJSONCodec.decodePayload([RawParseRecord].self, from: raw) else {
            return []
        }
        return list.map { $0.toDomain() }
    }

    public func parseCounts() async -> ParseRecordCounts {
        guard let raw = try? await callBridge(PythonBridgeFunction.parseCounts, args: [:]),
              let counts = try? BridgeJSONCodec.decodePayload(RawParseCounts.self, from: raw) else {
            return ParseRecordCounts()
        }
        return ParseRecordCounts(
            all: counts.all ?? 0,
            video: counts.video ?? 0,
            pan: counts.pan ?? 0,
            downloads: counts.downloads ?? 0
        )
    }

    public func renameParseRecord(id: Int64, title: String) async throws {
        let raw = try await callBridge(PythonBridgeFunction.parseRename, args: [
            "row_id": id,
            "title": title
        ])
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    public func moveParseRecord(id: Int64, sectionID: Int64?) async throws {
        let raw = try await callBridge(PythonBridgeFunction.parseMove, args: [
            "row_id": id,
            "section_id": sectionID ?? -1
        ])
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    public func deleteParseRecord(id: Int64) async throws {
        let raw = try await callBridge(PythonBridgeFunction.parseDelete, args: [
            "row_id": id
        ])
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    public func clearParseRecords(kind: SectionKind?) async throws {
        let raw = try await callBridge(PythonBridgeFunction.parseClear, args: [
            "kind": kind?.rawValue ?? ""
        ])
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    // MARK: - Sections

    public func sections() async -> [LibrarySection] {
        guard let raw = try? await callBridge(PythonBridgeFunction.historySections, args: [:]),
              let list = try? BridgeJSONCodec.decodePayload([RawSection].self, from: raw) else {
            return []
        }
        return list.map { $0.toDomain() }
    }

    public func createSection(name: String, iconName: String, kind: SectionKind) async throws -> Int64 {
        let raw = try await callBridge(PythonBridgeFunction.sectionCreate, args: [
            "name": name,
            "icon": iconName,
            "kind": kind.rawValue
        ])
        return try BridgeJSONCodec.decodeID(from: raw)
    }

    public func updateSection(id: Int64, name: String, iconName: String) async throws {
        let raw = try await callBridge(PythonBridgeFunction.sectionUpdate, args: [
            "section_id": id,
            "name": name,
            "icon": iconName
        ])
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    public func setSectionHidden(id: Int64, hidden: Bool) async throws {
        let raw = try await callBridge(PythonBridgeFunction.sectionHidden, args: [
            "section_id": id,
            "hidden": hidden
        ])
        try BridgeJSONCodec.verifySuccess(from: raw)
    }

    public func deleteSection(id: Int64) async throws -> Bool {
        let raw = try await callBridge(PythonBridgeFunction.sectionDelete, args: [
            "section_id": id
        ])
        return try BridgeJSONCodec.decodeBool(from: raw)
    }

    // MARK: - Bridge Call Helper

    private func callBridge(_ function: String, args: [String: Any]) async throws -> String {
        let argsJSON = try BridgeJSONCodec.encodeObject(args)
        return try await runtime.call(function: function, argsJSON: argsJSON)
    }
}

// MARK: - Shared Python Bridge JSON Codec (Queue + Library)

enum BridgeJSONCodec {
    static func encodeObject(_ object: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let text = String(data: data, encoding: .utf8) else {
            throw PythonBridgeError.encodingFailed("无法编码参数 JSON")
        }
        return text
    }

    static func encodeEncodable<T: Encodable>(_ value: T) throws -> String {
        do {
            let data = try JSONEncoder().encode(value)
            guard let text = String(data: data, encoding: .utf8) else {
                throw PythonBridgeError.encodingFailed("UTF-8 编码失败")
            }
            return text
        } catch let err as PythonBridgeError {
            throw err
        } catch {
            throw PythonBridgeError.encodingFailed(error.localizedDescription)
        }
    }

    /// Checks for `{"ok": false, "code": ..., "error": ...}` and throws `PythonBridgeError.remoteError`.
    static func verifySuccess(from rawJSON: String) throws {
        guard let data = rawJSON.data(using: .utf8) else {
            throw PythonBridgeError.decodingFailed("空响应")
        }
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ok = dict["ok"] as? Bool, ok == false {
            let code = (dict["code"] as? String) ?? "bridge_error"
            let message = (dict["error"] as? String) ?? "未知错误"
            throw PythonBridgeError.remoteError(code: code, message: message)
        }
    }

    /// Extracts the inner payload from either `{"ok": true, "data": <T>}`,
    /// double-encoded `{"ok": true, "data": "<json>"}`, or raw `<T>`.
    static func decodePayload<T: Decodable>(_ type: T.Type, from rawJSON: String) throws -> T {
        try verifySuccess(from: rawJSON)
        guard let rawData = rawJSON.data(using: .utf8) else {
            throw PythonBridgeError.decodingFailed("响应不是有效的 UTF-8")
        }
        let decoder = JSONDecoder()

        if let envelopeObj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
           envelopeObj["ok"] as? Bool == true,
           let inner = envelopeObj["data"] {
            if let innerString = inner as? String {
                if let direct = innerString as? T {
                    return direct
                }
                if let nestedData = innerString.data(using: .utf8),
                   let decoded = try? decoder.decode(T.self, from: nestedData) {
                    return decoded
                }
            }
            if JSONSerialization.isValidJSONObject(inner),
               let innerData = try? JSONSerialization.data(withJSONObject: inner, options: []) {
                do {
                    return try decoder.decode(T.self, from: innerData)
                } catch {
                    throw PythonBridgeError.decodingFailed(error.localizedDescription)
                }
            }
            if let direct = inner as? T {
                return direct
            }
        }

        do {
            return try decoder.decode(T.self, from: rawData)
        } catch {
            throw PythonBridgeError.decodingFailed(error.localizedDescription)
        }
    }

    static func decodeID(from rawJSON: String) throws -> Int64 {
        try verifySuccess(from: rawJSON)
        guard let rawData = rawJSON.data(using: .utf8) else {
            throw PythonBridgeError.decodingFailed("空响应")
        }
        let obj = try? JSONSerialization.jsonObject(with: rawData, options: [.fragmentsAllowed])
        if let dict = obj as? [String: Any] {
            if let data = dict["data"] {
                if let id = extractInt64(data) { return id }
                if let innerDict = data as? [String: Any], let id = extractInt64(innerDict["id"]) { return id }
            }
            if let id = extractInt64(dict["id"]) { return id }
        }
        if let id = extractInt64(obj) { return id }
        throw PythonBridgeError.decodingFailed("无法解析返回的整数 ID：\(rawJSON)")
    }

    static func decodeBool(from rawJSON: String) throws -> Bool {
        try verifySuccess(from: rawJSON)
        guard let rawData = rawJSON.data(using: .utf8) else {
            throw PythonBridgeError.decodingFailed("空响应")
        }
        let obj = try? JSONSerialization.jsonObject(with: rawData, options: [.fragmentsAllowed])
        if let dict = obj as? [String: Any] {
            if let data = dict["data"] {
                if let b = extractBool(data) { return b }
                if let innerDict = data as? [String: Any], let b = extractBool(innerDict["deleted"] ?? innerDict["ok"]) {
                    return b
                }
            }
            if let b = extractBool(dict["deleted"]) { return b }
        }
        if let b = extractBool(obj) { return b }
        throw PythonBridgeError.decodingFailed("无法解析返回的布尔值：\(rawJSON)")
    }

    private static func extractInt64(_ value: Any?) -> Int64? {
        if let num = value as? NSNumber {
            // Avoid treating JSON booleans as integer IDs.
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            return num.int64Value
        }
        if let str = value as? String {
            return Int64(str)
        }
        return nil
    }

    private static func extractBool(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let num = value as? NSNumber { return num.intValue != 0 }
        if let str = value as? String {
            let lower = str.lowercased()
            if lower == "true" || lower == "1" { return true }
            if lower == "false" || lower == "0" { return false }
        }
        return nil
    }
}

// MARK: - Raw Python Wire Models (`app/history.py`)

private struct RawHistoryItem: Decodable {
    let id: Int64
    let title: String?
    let orig_title: String?
    let platform: String?
    let uploader: String?
    let url: String?
    let quality: String?
    let filepath: String?
    let size: Int64?
    let ts: Double?
    let section_id: Int64?
    let kind: String?
    let count: Int?
    let exists: Bool?

    func toDomain(paths: StoragePaths) -> HistoryItem {
        let uri = paths.relocatedSavedURI(filepath ?? "")
        let resolvedExists: Bool
        if let exists {
            resolvedExists = exists
        } else if uri.hasPrefix("photos://") {
            resolvedExists = true
        } else if let url = URL(string: uri), url.isFileURL {
            resolvedExists = FileManager.default.fileExists(atPath: url.path)
        } else if uri.hasPrefix("/") {
            resolvedExists = FileManager.default.fileExists(atPath: uri)
        } else {
            resolvedExists = !uri.isEmpty
        }

        return HistoryItem(
            id: id,
            title: title ?? orig_title ?? "",
            platform: platform ?? "",
            sourceURL: url ?? "",
            savedURI: uri,
            sizeBytes: size ?? 0,
            createdAt: Date(timeIntervalSince1970: ts ?? 0),
            sectionID: section_id,
            exists: resolvedExists,
            originalTitle: orig_title ?? title ?? "",
            uploader: uploader ?? "",
            quality: quality ?? "",
            kind: SectionKind(rawValue: kind ?? "video") ?? .video,
            itemCount: count ?? 0
        )
    }
}

private struct RawParseRecord: Decodable {
    let id: Int64
    let kind: String?
    let pkey: String?
    let title: String?
    let orig_title: String?
    let platform: String?
    let uploader: String?
    let url: String?
    let info: String?
    let count: Int?
    let size: Int64?
    let ts: Double?
    let section_id: Int64?

    func toDomain() -> ParseRecord {
        ParseRecord(
            id: id,
            kind: SectionKind(rawValue: kind ?? "video") ?? .video,
            parseKey: pkey ?? "",
            title: title ?? orig_title ?? "",
            originalTitle: orig_title ?? title ?? "",
            platform: platform ?? "",
            uploader: uploader ?? "",
            sourceURL: url ?? "",
            summaryInfo: info ?? "",
            count: count ?? 0,
            sizeBytes: size ?? 0,
            createdAt: Date(timeIntervalSince1970: ts ?? 0),
            sectionID: section_id
        )
    }
}

private struct RawParseCounts: Decodable {
    let all: Int?
    let video: Int?
    let pan: Int?
    let downloads: Int?
}

private struct RawSection: Decodable {
    let id: Int64
    let name: String?
    let icon: String?
    let kind: String?
    let count: Int?
    let builtin: FlexibleBool?
    let hidden: FlexibleBool?

    func toDomain() -> LibrarySection {
        LibrarySection(
            id: id,
            name: name ?? "",
            iconName: icon ?? "folder",
            kind: SectionKind(rawValue: kind ?? "video") ?? .video,
            itemCount: count ?? 0,
            isBuiltin: builtin?.value ?? false,
            isHidden: hidden?.value ?? false
        )
    }
}

private struct FlexibleBool: Decodable {
    let value: Bool

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let bool = try? container.decode(Bool.self) {
            self.value = bool
        } else if let int = try? container.decode(Int.self) {
            self.value = int != 0
        } else {
            self.value = false
        }
    }
}
