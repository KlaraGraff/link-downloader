import Foundation

/// Reads a remote file for one clip in few, larger requests.
///
/// Every `readRange` is a round trip to the server, so small requests one after the other are slow. This starts
/// small, asks for more as a place in the file is read on, and after 2 MB fetches the next piece while the current
/// one is used. Short clips therefore read no more than before, which matters on mobile data. Later about half of
/// what was already used in that place can be fetched too much, and never over 2 MB.
actor ClipReadAhead {
    static let smallest: Int64 = 256 * 1024
    static let largest: Int64 = 1024 * 1024
    static let aheadAfter: Int64 = 2 * 1024 * 1024
    private static let keptPieces = 8
    private static let keptPlaces = 8

    private struct Piece {
        let id: Int
        let start: Int64
        let end: Int64
        let task: Task<Data, Error>
    }

    /// The index and the media data are read in turn, so each place in the file is followed on its own.
    private struct Place {
        let start: Int64
        var end: Int64
    }

    private let source: any ClipByteSource
    private var pieces: [Piece] = []    // most recently used last
    private var places: [Place] = []    // most recently used last
    private var lastID = 0
    private var closed = false

    init(source: any ClipByteSource) {
        self.source = source
    }

    /// The bytes from `start`, as many as are at hand and at most up to `end`. Empty when the source has no more.
    func read(from start: Int64, upTo end: Int64) async throws -> Data {
        let end = min(end, source.totalBytes)
        guard start >= 0, start < end else { return Data() }
        guard !closed else { throw CancellationError() }

        let used = usedBytes(at: start)
        let piece = piece(at: start, used: used)
        if used >= Self.aheadAfter, piece.end < source.totalBytes {
            _ = self.piece(at: piece.end, used: used)
            touch(piece)
        }

        let data = try await piece.task.value
        let from = Int(start - piece.start)
        guard from < data.count else {
            forget(piece.id)
            return Data()
        }
        let to = min(data.count, Int(end - piece.start))
        noteUsed(from: start, to: piece.start + Int64(to))
        return data.subdata(in: data.startIndex + from ..< data.startIndex + to)
    }

    func close() {
        closed = true
        for piece in pieces { piece.task.cancel() }
        pieces.removeAll()
    }

    private func piece(at start: Int64, used: Int64) -> Piece {
        if let known = pieces.last(where: { $0.start <= start && start < $0.end }) {
            touch(known)
            return known
        }
        let size = min(Self.largest, max(Self.smallest, used / 4))
        // Stop where a piece that is already here begins.
        let next = pieces.map(\.start).filter { $0 > start }.min() ?? .max
        let end = min(start + size, source.totalBytes, next)
        lastID += 1
        let id = lastID
        let piece = Piece(id: id, start: start, end: end, task: Task.detached(priority: .utility) { [source] in
            do {
                return try await source.readRange(start: start, end: end)
            } catch {
                await self.forget(id)       // also when nobody waits for it: the next read asks again
                throw error
            }
        })
        pieces.append(piece)
        if pieces.count > Self.keptPieces { pieces.removeFirst() }
        return piece
    }

    private func touch(_ piece: Piece) {
        guard let index = pieces.firstIndex(where: { $0.id == piece.id }) else { return }
        pieces.append(pieces.remove(at: index))
    }

    private func forget(_ id: Int) {
        pieces.removeAll { $0.id == id }
    }

    private func placeIndex(at start: Int64) -> Int? {
        places.lastIndex { $0.start <= start && start <= $0.end + Self.smallest }
    }

    private func usedBytes(at start: Int64) -> Int64 {
        placeIndex(at: start).map { places[$0].end - places[$0].start } ?? 0
    }

    private func noteUsed(from start: Int64, to end: Int64) {
        var place = placeIndex(at: start).map { places.remove(at: $0) } ?? Place(start: start, end: end)
        place.end = max(place.end, end)
        places.append(place)
        if places.count > Self.keptPlaces { places.removeFirst() }
    }
}
