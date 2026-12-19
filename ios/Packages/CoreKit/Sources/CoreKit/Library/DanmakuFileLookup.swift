import Foundation
import CryptoKit

/// Finds the danmaku XML that `LiveDownloadQueue` saved for a downloaded video.
///
/// The queue stores it as `Documents/链接解析下载器/弹幕/<baseName>.xml`, where
/// `baseName = "<safeTitle> [<tag>]"` (burned copies add ` [弹幕版]`). The video itself lives in
/// Photos or `…/视频/`; live playback uses a per-asset link because copy suffixes can differ.
/// File-system work only; call it off the main thread.
public struct DanmakuFileLookup: Sendable {
    public let directory: URL
    private var links: URL?
    private let sanitize: @Sendable (String, Int) -> String

    /// - Parameter sanitize: the saver's `safeFilename(_:maxLength:)`, so names match what was written.
    public init(directory: URL, sanitize: @escaping @Sendable (String, Int) -> String) {
        self.directory = directory
        self.sanitize = sanitize
    }

    public init(paths: StoragePaths, saver: any MediaSaver) {
        self.init(directory: paths.documentsCategoryDir(.danmaku)) { saver.safeFilename($0, maxLength: $1) }
        links = paths.applicationSupport.appendingPathComponent("DanmakuLinks", isDirectory: true)
    }

    /// `<baseName>.xml`, or the newest `<baseName> (n).xml` the saver wrote when the name was taken.
    public func url(baseName: String) -> URL? {
        let stem = Self.fileStem(sanitize(baseName, 100))   // as NativeMediaSaver.saveExtra names "<baseName>.xml"
        let exact = directory.appendingPathComponent("\(stem).xml", isDirectory: false)
        if FileManager.default.fileExists(atPath: exact.path) { return exact }
        return newest { name in
            guard name.hasPrefix("\(stem) ("), name.hasSuffix(").xml") else { return false }
            return Int(name.dropFirst(stem.count + 2).dropLast(5)) != nil
        }
    }

    /// Player target given by title and quality tag (e.g. the task's `tag`). If that exact name is
    /// missing (no tag, or the history label differs from the tag), any `<safeTitle> [*].xml`
    /// matches and the newest wins.
    public func url(title: String, tag: String? = nil, burned: Bool = false) -> URL? {
        let safeTitle = NativeMediaSaver.truncated(sanitize(title, 80), maxUTF8Bytes: Self.titleBytes)   // as the queue
        if let tag, !tag.isEmpty {
            let base = burned ? "\(safeTitle) [\(tag)] [弹幕版]" : "\(safeTitle) [\(tag)]"
            if let found = url(baseName: base) { return found }
        }
        let prefix = Self.fileStem(sanitize(safeTitle, 100)) + " ["
        return newest { $0.hasSuffix(".xml") && $0.hasPrefix(prefix) }
    }

    // Files can reuse a path after deletion. Include creation time and inode, independent of sandbox root.
    private static func identity(_ uri: String) -> String? {
        if uri.hasPrefix("photos://") { return uri }
        guard let url = URL(string: uri), url.isFileURL,
              let info = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = info[.systemFileNumber] as? NSNumber, let created = info[.creationDate] as? Date else { return nil }
        return "\(url.lastPathComponent):\(inode):\(created.timeIntervalSince1970)"
    }

    private func link(for uri: String) -> URL? {
        guard let links, let identity = Self.identity(uri) else { return nil }
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return links.appendingPathComponent(key)
    }

    public func associate(xml: URL, with uri: String) throws {
        guard let file = link(for: uri), let identity = Self.identity(xml.absoluteString) else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode([xml.lastPathComponent, identity]).write(to: file, options: .atomic)
    }

    /// Never guess by title or copy number. Even a single matching XML may belong to a different clip.
    public func liveURL(stem: String, history: HistoryItem?, assetURI: String) -> URL? {
        let base = Self.droppingCopySuffix(stem)
        guard !base.contains("[弹幕版]"), history?.quality.hasSuffix("弹幕版") != true,
              let file = link(for: assetURI), let data = try? Data(contentsOf: file),
              let pair = try? JSONDecoder().decode([String].self, from: data), pair.count == 2,
              pair[0] == (pair[0] as NSString).lastPathComponent, pair[0].hasSuffix(".xml") else { return nil }
        let xml = directory.appendingPathComponent(pair[0])
        return Self.identity(xml.absoluteString) == pair[1] ? xml : nil
    }

    /// History row: first the saved file's own name (Files destination), then the title + quality.
    public func url(for item: HistoryItem) -> URL? {
        if let saved = URL(string: item.savedURI), saved.isFileURL {
            let stem = saved.deletingPathExtension().lastPathComponent
            if let found = url(baseName: stem) ?? url(baseName: Self.droppingCopySuffix(stem)) { return found }
        }
        let burned = item.quality.hasSuffix("弹幕版")
        let tag = burned
            ? String(item.quality.dropLast("弹幕版".count)).trimmingCharacters(in: .whitespaces)
            : item.quality
        for title in [item.originalTitle, item.title] where !title.isEmpty {
            if let found = url(title: title, tag: tag, burned: burned) { return found }
        }
        return nil
    }

    /// Queue's title cap (`LiveDownloadQueue`: 150 UTF-8 bytes, leaving room for " [tag] [弹幕版]").
    static let titleBytes = 150

    /// Same byte cap `NativeMediaSaver.sanitizedFilenameWithExtension` applies before adding ".xml".
    static func fileStem(_ cleaned: String) -> String {
        NativeMediaSaver.truncated(cleaned, maxUTF8Bytes: NativeMediaSaver.maxFilenameBytes - ".xml".utf8.count)
    }

    /// `"名字 (2)"` → `"名字"`: the video and its XML can get different copy numbers.
    static func droppingCopySuffix(_ stem: String) -> String {
        guard stem.hasSuffix(")"), let open = stem.range(of: " (", options: .backwards),
              Int(stem[open.upperBound..<stem.index(before: stem.endIndex)]) != nil else { return stem }
        return String(stem[..<open.lowerBound])
    }

    private func newest(where match: (String) -> Bool) -> URL? {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )) ?? []
        return files
            .filter { match($0.lastPathComponent) }
            .compactMap { url -> (URL, Date)? in
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
                return (url, values.contentModificationDate ?? .distantPast)
            }
            .max { $0.1 < $1.1 }?.0
    }
}
