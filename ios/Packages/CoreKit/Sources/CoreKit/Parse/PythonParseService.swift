import Foundation

/// Concrete `ParseService` delegating link extraction, parsing, collections, covers, and comments
/// to embedded Python (`ios_bridge.py` → `android_bridge.py`). All JSON decoding runs off the main thread.
public final class PythonParseService: ParseService, @unchecked Sendable {
    let runtime: any PythonRuntime
    private let hostServices: HostServicesImpl?

    public init(runtime: any PythonRuntime, hostServices: HostServicesImpl? = nil) {
        self.runtime = runtime
        self.hostServices = hostServices
    }

    public func unwrapLinks(in text: String) async -> String {
        guard let args = try? PythonBridgeJSON.encode(["text": text]),
              let raw = try? await runtime.call(function: PythonBridgeFunction.unwrapLinks, argsJSON: args),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.unwrapLinks),
              let unwrapped = dict["text"] as? String else {
            return text
        }
        return unwrapped
    }

    public func extractURLs(from text: String) async -> [String] {
        guard let args = try? PythonBridgeJSON.encode(["text": text]),
              let raw = try? await runtime.call(function: PythonBridgeFunction.extractURLs, argsJSON: args),
              let value = try? PythonBridgeJSON.unwrapAny(raw, function: PythonBridgeFunction.extractURLs) else {
            return []
        }
        if let dict = value as? [String: Any], let urls = dict["urls"] as? [String] {
            return urls
        }
        if let urls = value as? [String] {
            return urls
        }
        return []
    }

    public func noLinkReason(for text: String) async -> String? {
        guard let args = try? PythonBridgeJSON.encode(["text": text]),
              let raw = try? await runtime.call(function: PythonBridgeFunction.noLinkReason, argsJSON: args),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.noLinkReason),
              let reason = dict["reason"] as? String,
              !reason.isEmpty else {
            return nil
        }
        return reason
    }

    public func needsQueue(url: String) async -> Bool {
        guard let args = try? PythonBridgeJSON.encode(["url": url]),
              let raw = try? await runtime.call(function: PythonBridgeFunction.needsQueue, argsJSON: args),
              let dict = try? PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.needsQueue) else {
            return false
        }
        return PythonBridgeJSON.boolValue(dict["needs_queue"]) ?? false
    }

    public func parse(url: String) async throws -> ParsedMedia {
        let outcome = try await parseOutcome(
            url: url,
            probeCollection: true,
            cardID: UUID().uuidString,
            onNote: { _ in true }
        )
        switch outcome {
        case .video(let media):
            return media
        case .multipleVideos(let list):
            if let first = list.first {
                return first
            }
            throw ParseErrorInfo(title: "未找到可下载的视频", body: "")
        case .videosAndPlaylist(let list, _):
            if let first = list.first {
                return first
            }
            throw ParseErrorInfo(title: "该链接是合集或播放列表，请在选集界面选择视频", body: "")
        case .playlist(let sheet):
            throw ParseErrorInfo(title: "「\(sheet.title)」是合集或播放列表，请在选集界面选择视频", body: sheet.summary)
        }
    }

    public func parseOutcome(
        url: String,
        probeCollection: Bool,
        cardID: String,
        onNote: @escaping @Sendable (String) -> Bool
    ) async throws -> ParseOutcome {
        try await parseOutcome(url: url, probeCollection: probeCollection, cardID: cardID, more: false, onNote: onNote)
    }

    public func parseOutcome(
        url: String,
        probeCollection: Bool,
        cardID: String,
        more: Bool,
        onNote: @escaping @Sendable (String) -> Bool
    ) async throws -> ParseOutcome {
        let queued = more ? false : await needsQueue(url: url) // a line already takes one at a time
        hostServices?.registerParseNoteHandler(cardID: cardID, handler: onNote)
        defer { hostServices?.unregisterParseNoteHandler(cardID: cardID) }

        let args = try PythonBridgeJSON.encode([
            "url": url,
            "probe": probeCollection,
            "card_id": cardID,
            "more": more,
            "needs_queue": queued
        ])
        let raw = try await runtime.call(function: PythonBridgeFunction.parse, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.parse)

        if let errorTitle = dict["error"] as? String, !errorTitle.isEmpty {
            throw Self.decodeParseError(dict, title: errorTitle)
        }

        let videosRaw = dict["videos"] as? [[String: Any]]
        let playlistRaw = dict["playlist"] as? [String: Any]

        func media(_ raw: [String: Any]) -> ParsedMedia {
            var value = Self.decodeMedia(raw, fallbackURL: url)
            if !value.key.isEmpty {
                value.parseOwner = ParseResultOwner(runtime: runtime, key: value.key)
            }
            return value
        }
        if let playlistRaw {
            let playlist = ownedPlaylist(playlistRaw, fallbackKey: "")
            if let videosRaw { return .videosAndPlaylist(videosRaw.map(media), playlist) }
            return .playlist(playlist)
        }
        if let videosRaw { return .multipleVideos(videosRaw.map(media)) }
        return .video(media(dict))
    }

    private func ownedPlaylist(_ raw: [String: Any], fallbackKey: String) -> PlaylistSheet {
        var sheet = Self.decodePlaylist(raw, fallbackKey: fallbackKey)
        if let key = raw["key"] as? String, !key.isEmpty {
            sheet.parseOwner = ParseResultOwner(runtime: runtime, key: key)
        }
        return sheet
    }

    public func cancel(cardID: String) async {
        await runtime.cancelParse(cardID: cardID)
    }

    public func collectionEntries(key: String) async throws -> PlaylistSheet {
        let args = try PythonBridgeJSON.encode(["key": key])
        let raw = try await runtime.call(function: PythonBridgeFunction.collectionEntries, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.collectionEntries)
        if let error = dict["error"] as? String, !error.isEmpty {
            throw ParseErrorInfo(title: error, body: "")
        }
        return Self.decodePlaylist(dict, fallbackKey: key)
    }

    public func collectionSwitch(key: String, source: String) async throws -> [EpisodeEntry] {
        let args = try PythonBridgeJSON.encode(["key": key, "source": source])
        let raw = try await runtime.call(function: PythonBridgeFunction.collectionSwitch, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.collectionSwitch)
        if let error = dict["error"] as? String, !error.isEmpty {
            throw ParseErrorInfo(title: error, body: "")
        }
        let entriesRaw = (dict["entries"] as? [[String: Any]]) ?? []
        return Self.decodeEpisodes(entriesRaw)
    }

    public func biliFavorites() async throws -> PlaylistSheet {
        let raw = try await runtime.call(function: PythonBridgeFunction.biliFavorites, argsJSON: "{}")
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.biliFavorites)
        if let error = dict["error"] as? String, !error.isEmpty {
            throw ParseErrorInfo(title: error, body: "")
        }
        guard let playlistDict = dict["playlist"] as? [String: Any] else {
            throw PythonBridgeError.decodingFailed("bili_favorites: missing playlist object")
        }
        return ownedPlaylist(playlistDict, fallbackKey: "bililist:favorites")
    }

    public func downloadCover(mediaKey: String, outputDirectory: URL) async throws -> URL {
        let args = try PythonBridgeJSON.encode([
            "key": mediaKey,
            "out_dir": outputDirectory.path
        ])
        let raw = try await runtime.call(function: PythonBridgeFunction.cover, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.cover)
        if let error = dict["error"] as? String, !error.isEmpty {
            throw PythonBridgeError.remoteError(code: "cover_failed", message: error)
        }
        guard let path = dict["path"] as? String, !path.isEmpty else {
            throw PythonBridgeError.decodingFailed("cover: missing path")
        }
        return URL(fileURLWithPath: path)
    }

    public func fetchComments(
        url: String,
        options: CommentFetchOptions,
        outputRoot: URL,
        jobID: String,
        onProgress: @escaping @Sendable (CommentProgress) -> Void
    ) async throws -> CommentFetchResult {
        hostServices?.registerCommentProgressHandler(jobID: jobID, handler: onProgress)
        defer { hostServices?.unregisterCommentProgressHandler(jobID: jobID) }

        var formats: [String] = []
        if options.exportHTML { formats.append("html") }
        if options.exportCSV { formats.append("csv") }
        if options.exportXLSX { formats.append("xlsx") }
        if formats.isEmpty { formats = ["html"] }

        let optsDict: [String: Any] = [
            "max_main": options.maxMainComments,
            "sub_mode": options.includeReplies ? "all" : "none",
            "images": options.includePictures,
            "formats": formats
        ]
        let args = try PythonBridgeJSON.encode([
            "url": url,
            "options": optsDict,
            "out_root": outputRoot.path,
            "job_id": jobID,
            "yt_key": options.youtubeAPIKey
        ])
        let raw = try await runtime.call(function: PythonBridgeFunction.commentsFetch, argsJSON: args)
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.commentsFetch)
        if let error = dict["error"] as? String, !error.isEmpty {
            throw PythonBridgeError.remoteError(code: "comments_failed", message: error)
        }

        let files = (dict["files"] as? [String: String]) ?? [:]
        let pics = (dict["pics"] as? [String]) ?? []
        // `stopped` is the reason in words ("" = nothing is missing), not a Bool. It comes first in the notes.
        let stopped = (dict["stopped"] as? String) ?? ""
        let notes = (stopped.isEmpty ? [] : ["没有抓完：\(stopped)"]) + ((dict["notes"] as? [String]) ?? [])

        return CommentFetchResult(
            key: (dict["key"] as? String) ?? "",
            title: (dict["title"] as? String) ?? "",
            outputDirectory: (dict["out_dir"] as? String) ?? outputRoot.path,
            folderName: (dict["folder"] as? String) ?? "",
            files: files,
            pictureRelativePaths: pics,
            mainCount: PythonBridgeJSON.intValue(dict["n_main"]) ?? 0,
            subCount: PythonBridgeJSON.intValue(dict["n_sub"]) ?? 0,
            pictureCount: PythonBridgeJSON.intValue(dict["n_pics"]) ?? 0,
            stoppedEarly: !stopped.isEmpty,
            notes: notes
        )
    }

    public func cancelComments(jobID: String) async {
        guard let args = try? PythonBridgeJSON.encode(["job_id": jobID]) else { return }
        _ = try? await runtime.call(function: PythonBridgeFunction.cancelComments, argsJSON: args)
    }

    // MARK: - Payload Decoders (aligned 1:1 with android_bridge.py)

    static func decodeParseError(_ dict: [String: Any], title: String) -> ParseErrorInfo {
        let actRaw = (dict["act"] as? String) ?? ""
        let action = ParseErrorAction(rawValue: actRaw) ?? .none
        let raw = (dict["raw"] as? String) ?? ""
        let log = (dict["log"] as? String) ?? ""
        let combinedLog = [raw, log].filter { !$0.isEmpty }.joined(separator: "\n")

        var info = ParseErrorInfo(
            title: title,
            body: (dict["body"] as? String) ?? "",
            actionHint: actRaw.isEmpty ? nil : actRaw,
            action: action,
            site: (dict["site"] as? String) ?? "",
            isDead: PythonBridgeJSON.boolValue(dict["dead"]) ?? false,
            helpTopic: (dict["help"] as? String) ?? "",
            isOutdated: PythonBridgeJSON.boolValue(dict["outdated"]) ?? false,
            latestError: (dict["latest_error"] as? String) ?? "",
            rawLog: combinedLog
        )
        info.stop = PythonBridgeJSON.intValue(dict["stop"]) ?? 0
        info.page = (dict["page"] as? String) ?? ""
        return info
    }

    static func decodeMedia(_ dict: [String: Any], fallbackURL: String) -> ParsedMedia {
        let key = (dict["key"] as? String) ?? ""
        let sourceURL = (dict["url"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackURL
        let title = (dict["title"] as? String) ?? sourceURL
        let platform = (dict["platform"] as? String) ?? ""
        let uploader = (dict["uploader"] as? String) ?? ""
        let durationRaw = PythonBridgeJSON.doubleValue(dict["duration"]) ?? 0
        let durationSeconds: Double? = durationRaw > 0 ? durationRaw : nil
        let thumbRaw = (dict["thumbnail"] as? String) ?? ""
        let coverURL = thumbRaw.isEmpty ? nil : URL(string: thumbRaw)

        let optionsRaw = (dict["options"] as? [[String: Any]]) ?? []
        let options: [MediaOption] = optionsRaw.enumerated().map { idx, opt in
            let label = (opt["label"] as? String) ?? ""
            let tag = (opt["tag"] as? String) ?? label
            let kindRaw = (opt["kind"] as? String) ?? "video"
            let kind = MediaOptionKind(rawValue: kindRaw) ?? .video
            let sizeRaw = PythonBridgeJSON.int64Value(opt["size"]) ?? 0
            let sizeBytes: Int64? = sizeRaw > 0 ? sizeRaw : nil
            let res = PythonBridgeJSON.intValue(opt["res"]) ?? 0
            let streams = PythonBridgeJSON.intValue(opt["streams"]) ?? 1
            let save = (opt["save"] as? String) ?? ""
            let container = inferContainer(label: label, kind: kind)
            var option = MediaOption(
                id: idx,
                label: label,
                container: container,
                sizeBytes: sizeBytes,
                tag: tag,
                kind: kind,
                resolution: res,
                streamCount: streams,
                gallerySaveLabel: save
            )
            option.original = PythonBridgeJSON.boolValue(opt["original"])
            option.premium = PythonBridgeJSON.boolValue(opt["premium"])
            option.preview = PythonBridgeJSON.boolValue(opt["preview"])
            if MediaOptionKind(rawValue: kindRaw) == nil { option.isOtherKind = true }
            return option
        }

        let locked = (dict["locked"] as? String) ?? ""
        let subs = (dict["subs"] as? [String]) ?? []
        let hasDanmaku = PythonBridgeJSON.boolValue(dict["danmaku"]) ?? false
        let commentCount = PythonBridgeJSON.intValue(dict["comment_count"]) ?? 0

        let historyHits: [HistoryHit] = ((dict["history"] as? [[String: Any]]) ?? []).map { h in
            HistoryHit(
                quality: (h["quality"] as? String) ?? "",
                uri: (h["uri"] as? String) ?? "",
                timestamp: PythonBridgeJSON.doubleValue(h["ts"]) ?? 0
            )
        }

        let collection: CollectionSummary? = (dict["collection"] as? [String: Any]).map { col in
            CollectionSummary(
                kind: (col["kind"] as? String) ?? "",
                title: (col["title"] as? String) ?? "",
                currentIndex: PythonBridgeJSON.intValue(col["current"]) ?? -1,
                count: PythonBridgeJSON.intValue(col["count"]) ?? -1,
                positionLabel: (col["pos"] as? String) ?? ""
            )
        }

        let gallerySummary = (dict["gallery"] as? String) ?? ""
        let galleryImages = decodeGalleryImages(dict["images"])

        return ParsedMedia(
            id: key.isEmpty ? UUID().uuidString : key,
            key: key,
            videoKey: dict["video_key"] as? String,
            title: title,
            platform: platform,
            sourceURL: sourceURL,
            durationSeconds: durationSeconds,
            coverURL: coverURL,
            options: options,
            uploader: uploader,
            lockedFormatsNote: locked,
            subtitles: subs,
            hasDanmaku: hasDanmaku,
            commentCount: commentCount,
            historyHits: historyHits,
            collection: collection,
            gallerySummary: gallerySummary,
            galleryImages: galleryImages
        )
    }

    static func decodePlaylist(_ dict: [String: Any], fallbackKey: String) -> PlaylistSheet {
        let key = (dict["key"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackKey
        let entries = decodeEpisodes((dict["entries"] as? [[String: Any]]) ?? [])
        let sources: [EpisodeSource] = ((dict["sources"] as? [[String: Any]]) ?? []).map { s in
            EpisodeSource(
                key: (s["key"] as? String) ?? "",
                label: (s["label"] as? String) ?? "",
                count: PythonBridgeJSON.intValue(s["count"]) ?? 0
            )
        }

        return PlaylistSheet(
            key: key,
            kind: (dict["kind"] as? String) ?? "playlist",
            title: (dict["title"] as? String) ?? "",
            platform: (dict["platform"] as? String) ?? "",
            uploader: (dict["uploader"] as? String) ?? "",
            label: (dict["label"] as? String) ?? "",
            summary: (dict["summary"] as? String) ?? "",
            currentIndex: PythonBridgeJSON.intValue(dict["current"]) ?? -1,
            entries: entries,
            episodeCount: PythonBridgeJSON.intValue(dict["episodes"]) ?? entries.count,
            activeSource: (dict["source"] as? String) ?? "",
            sources: sources
        )
    }

    static func decodeEpisodes(_ rawEntries: [[String: Any]]) -> [EpisodeEntry] {
        rawEntries.enumerated().map { idx, item in
            EpisodeEntry(
                index: idx,
                url: (item["url"] as? String) ?? "",
                title: (item["title"] as? String) ?? "",
                durationSeconds: PythonBridgeJSON.doubleValue(item["duration"]) ?? 0,
                isInvalid: PythonBridgeJSON.boolValue(item["invalid"]) ?? false,
                groupTitle: (item["group"] as? String) ?? "",
                episodeNumber: PythonBridgeJSON.intValue(item["no"] ?? item["ep"]) ?? 0,
                partNumber: PythonBridgeJSON.intValue(item["p"] ?? item["part"]) ?? 0
            )
        }
    }

    private static func decodeGalleryImages(_ raw: Any?) -> [GalleryImageItem] {
        guard let list = raw as? [Any] else { return [] }
        var out: [GalleryImageItem] = []
        out.reserveCapacity(list.count)
        for (idx, item) in list.enumerated() {
            if let tuple = item as? [Any], tuple.count >= 4 {
                let index = PythonBridgeJSON.intValue(tuple[0]) ?? (idx + 1)
                let thumb = (tuple[1] as? String) ?? ""
                let live = PythonBridgeJSON.boolValue(tuple[2]) ?? false
                let original = (tuple[3] as? String) ?? ""
                out.append(GalleryImageItem(index: index, thumbnailURL: thumb, isLivePhoto: live, originalURL: original))
            } else if let dict = item as? [String: Any] {
                let index = PythonBridgeJSON.intValue(dict["i"] ?? dict["index"]) ?? (idx + 1)
                let thumb = (dict["thumb"] as? String) ?? ""
                let live = PythonBridgeJSON.boolValue(dict["live"]) ?? false
                let original = (dict["url"] as? String) ?? ""
                out.append(GalleryImageItem(index: index, thumbnailURL: thumb, isLivePhoto: live, originalURL: original))
            }
        }
        return out
    }

    static func inferContainer(label: String, kind: MediaOptionKind) -> String {
        let lower = label.lowercased()
        if lower.contains("webm") { return "webm" }
        if lower.contains("gif") { return "gif" }
        if lower.contains("mp3") { return "mp3" }
        if lower.contains("m4a") { return "m4a" }
        if lower.contains("flac") { return "flac" }
        switch kind {
        case .audio: return "m4a"
        case .gallery: return "jpg"
        case .video: return "mp4"
        }
    }
}
