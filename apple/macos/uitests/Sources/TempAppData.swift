import Foundation
import SQLite3
import XCTest

/// A throw-away data directory for one test. The app reads `APPDATA` (`apple/macos/bootstrap.py` only sets a
/// default), so with `APPDATA=<root>/appdata` it keeps settings, history and tasks in
/// `<root>/appdata/VideoDownloader` and never touches `~/Library/Application Support/VideoDownloader`.
final class TempAppData {
    let root: URL
    var appData: URL { root.appendingPathComponent("appdata") }
    var dataDir: URL { appData.appendingPathComponent("VideoDownloader") }
    var configURL: URL { dataDir.appendingPathComponent("config.json") }
    var downloads: URL { root.appendingPathComponent("downloads") }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-uitest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try writeConfig([:])
    }

    /// Settings the app reads at start; `tour_shown` skips the welcome tour.
    func writeConfig(_ extra: [String: Any]) throws {
        var config: [String: Any] = ["tour_shown": true, "download_dir": downloads.path]
        config.merge(extra) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted])
        try data.write(to: configURL)
    }

    /// Point the app at this data directory and check it is really under the temp folder.
    func configure(_ app: XCUIApplication, boundedHistory: Bool = false) {
        let tmp = FileManager.default.temporaryDirectory.standardizedFileURL.path
        precondition(appData.standardizedFileURL.path.hasPrefix(tmp), "test data dir must be under \(tmp)")
        app.launchEnvironment["APPDATA"] = appData.path
        // UI tests default to the legacy History list. Set true only for bounded-list coverage.
        app.launchEnvironment["LD_BOUNDED_HISTORY"] = boundedHistory ? "1" : "0"
    }

    /// A downloaded-video file plus a history record for it, as a schema-0 `history.db` that the app migrates
    /// at start (`app/history.py`: platform "YouTube" goes into the built-in YouTube section).
    func seedDownload(title: String, folderName: String, fileName: String, newerRecords: Int = 0) throws -> URL {
        let folder = root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(fileName)
        try Data(repeating: 0, count: 4096).write(to: file)

        var db: OpaquePointer?
        let dbPath = dataDir.appendingPathComponent("history.db").path
        guard sqlite3_open(dbPath, &db) == SQLITE_OK else {
            throw NSError(domain: "TempAppData", code: 1, userInfo: [NSLocalizedDescriptionKey: "open \(dbPath)"])
        }
        defer { sqlite3_close(db) }
        let create = """
            CREATE TABLE IF NOT EXISTS downloads (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                vkey TEXT NOT NULL, title TEXT, platform TEXT, uploader TEXT, url TEXT,
                quality TEXT, filepath TEXT, size INTEGER, ts REAL)
            """
        guard sqlite3_exec(db, create, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "TempAppData", code: 2, userInfo: [NSLocalizedDescriptionKey: "create table"])
        }
        var stmt: OpaquePointer?
        let insert = "INSERT INTO downloads (vkey, title, platform, uploader, url, quality, filepath, size, ts) "
            + "VALUES ('Youtube:uitest0001', ?, 'YouTube', 'uitest', 'https://www.youtube.com/watch?v=uitest0001', "
            + "'1080p', ?, 4096, ?)"
        guard sqlite3_prepare_v2(db, insert, -1, &stmt, nil) == SQLITE_OK else {
            throw NSError(domain: "TempAppData", code: 3, userInfo: [NSLocalizedDescriptionKey: "prepare insert"])
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, title, -1, transient)
        sqlite3_bind_text(stmt, 2, file.path, -1, transient)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NSError(domain: "TempAppData", code: 4, userInfo: [NSLocalizedDescriptionKey: "insert"])
        }
        // Newer records (listed above the target; their files do not exist).
        for i in 0..<newerRecords {
            let filler = "INSERT INTO downloads (vkey, title, platform, uploader, url, quality, filepath, size, ts) "
                + "VALUES ('Youtube:uitestfill\(i)', '界面测试占位\(i)', 'YouTube', 'uitest', "
                + "'https://www.youtube.com/watch?v=uitestfill\(i)', '720p', '\(root.path)/missing\(i).mp4', 0, "
                + "\(Date().timeIntervalSince1970 + Double(i + 1)))"
            guard sqlite3_exec(db, filler, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "TempAppData", code: 5, userInfo: [NSLocalizedDescriptionKey: "insert filler"])
            }
        }
        return file
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
