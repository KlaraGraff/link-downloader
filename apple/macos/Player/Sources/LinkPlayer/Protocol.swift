import Foundation

struct Movie: Equatable {
    let url: URL
    let xml: URL?
    let burned: Bool

    // A later open can discover or disable XML without changing the player item.
    mutating func updateIfSameVideo(_ target: Movie) -> Bool {
        guard url == target.url else { return false }
        self = target
        return true
    }
}

enum Command: Equatable {
    case open(Int, Movie)
    case focus(Int)
    case close(Int)
    case invalid(Int)
    case eof

    private struct Request: Decodable {
        let v, id: Int
        let type: String
        let videoPath, xmlPath: String?
        let burned: Bool?
    }

    static func decode(_ data: Data) -> Self {
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0),
              let r = try? JSONDecoder().decode(Request.self, from: data),
              r.id > 0, r.id <= 9_007_199_254_740_991 else { return .invalid(0) }
        guard r.v == 1 else { return .invalid(r.id) }
        if r.type != "open", r.videoPath != nil || r.xmlPath != nil || r.burned != nil {
            return .invalid(r.id)
        }
        switch r.type {
        case "open":
            guard let path = r.videoPath, path.hasPrefix("/"), !path.hasPrefix("//"),
                  !path.contains("\0"), !path.hasSuffix("/"), let burned = r.burned
            else { return .invalid(r.id) }
            let video = URL(filePath: path, directoryHint: .notDirectory)
            let stem = video.deletingPathExtension().lastPathComponent
            let marked = burned || stem.contains("[弹幕版]")
            let expected = video.deletingLastPathComponent()
                .appending(path: "弹幕数据", directoryHint: .isDirectory)
                .appending(path: stem + ".xml", directoryHint: .notDirectory)
            if let xml = r.xmlPath, marked || xml != expected.path { return .invalid(r.id) }
            return .open(r.id, Movie(url: video, xml: r.xmlPath == nil ? nil : expected, burned: marked))
        case "focus": return .focus(r.id)
        case "close": return .close(r.id)
        default: return .invalid(r.id)
        }
    }
}

struct Event: Encodable {
    enum Kind: String, Encodable { case ready, opened, state, error, closed, requestQuit }
    enum State: String, Encodable { case playing, paused, ended }
    enum Code: String, Encodable { case invalidRequest, unplayable, playbackFailed, noMovie }

    let v = 1
    let type: Kind
    let id: Int
    var state: State?
    var code: Code?

    func line() throws -> Data {
        try JSONEncoder().encode(self) + Data([10])
    }
}

// One frame at a time. Discard through LF on overflow, including across reads.
enum Input {
    static let limit = 16 * 1024

    static func listen(on pipe: FileHandle, receive: (Command) -> Bool) {
        // read(upToCount:) can wait for the entire requested size on a pipe.
        run(read: { pipe.availableData }, receive: receive)
    }

    static func run(read: () throws -> Data?, receive: (Command) -> Bool) {
        var line = Data()
        while let chunk = try? read(), !chunk.isEmpty {
            for byte in chunk {
                if byte == 10 {
                    guard receive(line.count > limit ? .invalid(0) : Command.decode(line)) else { return }
                    line.removeAll(keepingCapacity: true)
                } else if line.count <= limit {
                    line.append(byte)
                }
            }
        }
        if !line.isEmpty, !receive(.invalid(0)) { return }
        _ = receive(.eof)
    }
}
