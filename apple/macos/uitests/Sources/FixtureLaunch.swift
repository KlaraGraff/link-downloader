import Darwin
import Foundation
import SQLite3

/// Only the launched app receives this freshly generated APPDATA path. Its
/// schema migration creates the WAL and its open History connection keeps a
/// POSIX lock on the shared-memory file until exit. A stale file has no owner.
struct FixtureLaunch: Equatable {
    let pid: pid_t
    let token: Data

    static func prepare(in directory: URL) throws {
        let database = directory.appendingPathComponent("history.db")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(database.path, &db) == SQLITE_OK,
              sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    static func read(in directory: URL) -> FixtureLaunch? {
        let shm = directory.appendingPathComponent("history.db-shm")
        let fd = open(shm.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        // The first WAL-index header contains the two random WAL salts at
        // offset 32 (SQLite walformat.html, "WAL-Index Header"). Read them
        // from the same inode whose live lock we query, without taking a lock.
        var salts = [UInt8](repeating: 0, count: 8)
        guard pread(fd, &salts, 8, 32) == 8,
              salts.contains(where: { $0 != 0 }) else { return nil }
        var record = flock()
        record.l_type = Int16(F_WRLCK)
        record.l_whence = Int16(SEEK_SET)
        guard fcntl(fd, F_GETLK, &record) == 0, record.l_type != F_UNLCK,
              record.l_pid > 0 else { return nil }
        return FixtureLaunch(pid: record.l_pid, token: Data(salts))
    }

    func provesOwnership(of candidate: pid_t, current: FixtureLaunch?) -> Bool {
        pid == candidate && self == current
    }
}
