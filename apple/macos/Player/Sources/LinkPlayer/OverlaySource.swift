import Darwin
import Foundation
import MediaKit

// Serialize expensive work even when the user changes sizes or files repeatedly.
actor OverlaySource {
    static let byteLimit = 16 * 1024 * 1024
    static let entryLimit = 100_000

    func load(_ movie: Movie, read: (URL) throws -> Data = readFile) -> Data? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let stem = movie.url.deletingPathExtension().lastPathComponent
        guard !Task.isCancelled, !movie.burned, !stem.contains("[弹幕版]"),
              let xml = movie.xml, xml.isFileURL,
              xml.path == movie.url.deletingLastPathComponent()
                .appending(path: "弹幕数据", directoryHint: .isDirectory)
                .appending(path: stem + ".xml", directoryHint: .notDirectory).path,
              let data = try? read(xml), Self.valid(data) else { return nil }
        return data
    }

    private static func readFile(_ url: URL) throws -> Data {
        let folder = open(url.deletingLastPathComponent().path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY)
        guard folder >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(folder) }
        let fd = openat(folder, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...byteLimit).contains(Int(info.st_size)) else { throw CocoaError(.fileReadUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = try handle.read(upToCount: byteLimit + 1)
        guard let bytes, bytes.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
        return bytes
    }

    static func valid(_ data: Data) -> Bool {
        // Only UTF-8. Reject DTDs before either XMLParser can expand entities.
        guard (1...byteLimit).contains(data.count), !data.contains(0),
              String(data: data, encoding: .utf8) != nil,
              data.range(of: Data("<!DOCTYPE".utf8)) == nil else { return false }
        let parser = XMLParser(data: data)
        let limits = XMLLimits()
        parser.delegate = limits
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        return parser.parse() && parser.parserError == nil && limits.count > 0 && !limits.rejected
    }

    func timeline(_ data: Data, pixels: CGSize, options: DanmakuOptions) -> DanmakuTimeline? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard !Task.isCancelled, (0.7...1.6).contains(options.size),
              min(pixels.width, pixels.height) >= 1, max(pixels.width, pixels.height) <= 1920,
              max(pixels.width, pixels.height) <= 8 * min(pixels.width, pixels.height),
              let timeline = try? DanmakuTimeline(data: data, pixels: pixels, options: options),
              timeline.layout.hasSourceItems else { return nil }
        // Bound both the layer pool and the next second of pre-rendered images.
        let items = timeline.layout.items
        var first = 0, cost = 0.0
        func pixelsFor(_ item: DanmakuItem) -> Double {
            (item.estimatedWidth + 32) * (item.fontSize * 1.5 + 32)
        }
        for (index, item) in items.enumerated() {
            while items[first].startTime <= item.startTime - 9 {
                cost -= pixelsFor(items[first])
                first += 1
            }
            cost += pixelsFor(item)
            guard index - first < 512, cost <= 24_000_000 else { return nil }
        }
        return timeline
    }
}

// Preflight the same bytes MediaKit will parse, before any font conversion.
private final class XMLLimits: NSObject, XMLParserDelegate {
    var count = 0
    var rejected = false
    private var length: Int?

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard length == nil, !Task.isCancelled else { return reject(parser) }
        guard name == "d" else { return }
        count += 1
        guard count <= OverlaySource.entryLimit, let p = attributes["p"], p.utf8.count <= 512
        else { return reject(parser) }
        let fields = p.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count >= 4, let time = Double(fields[0]), (0...31_536_000).contains(time),
              let font = Int(fields[2]), (1...64).contains(font) else { return reject(parser) }
        length = 0
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let length else { return }
        self.length = length + string.utf8.count
        if length + string.utf8.count > 256 { reject(parser) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName: String?) {
        if name == "d" { length = nil }
    }

    private func reject(_ parser: XMLParser) {
        rejected = true
        parser.abortParsing()
    }
}

struct OverlayRevision {
    private(set) var current = 0

    mutating func advance() -> Int {
        current &+= 1
        return current
    }

    func accepts(_ revision: Int) -> Bool { current == revision }
}
