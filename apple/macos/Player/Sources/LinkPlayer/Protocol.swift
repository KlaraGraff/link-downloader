import Darwin
import Foundation

struct Movie: Equatable {
    let url: URL
    let xml: URL?
    let burned: Bool
}

// Capture all fields in a single fresh stat, never by re-reading the old URL.
struct VideoIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: time_t
    let nanoseconds: Int

    init(_ url: URL) throws {
        var info = stat()
        guard stat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }
}

struct ResolvedMovie: Equatable {
    let movie: Movie
    let identity: VideoIdentity

    init(_ movie: Movie) throws {
        self.movie = movie
        identity = try VideoIdentity(movie.url)
    }

    // A later open can discover or disable XML without changing the player item.
    mutating func updateIfSameVideo(_ target: ResolvedMovie) -> Bool {
        guard identity == target.identity else { return false }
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
