import Foundation
import GRDB
import os

/// GRDB-backed persistent store for `Application Support/ios.sqlite` (`downloads` & `bg_chunks`).
/// Uses WAL mode via `DatabasePool` on disk and executes all database I/O off the main thread.
public final class GRDBDownloadStore: DownloadStore, @unchecked Sendable {
    fileprivate static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "GRDBDownloadStore")

    private let writerProvider: LazyDatabaseWriterProvider

    /// Opens or creates a WAL-mode SQLite database at `databaseURL` and runs Schema v1 migrations synchronously.
    public init(databaseURL: URL) throws {
        let pool = try Self.openOnDisk(databaseURL: databaseURL)
        self.writerProvider = LazyDatabaseWriterProvider(eagerWriter: pool)
    }

    /// Convenience initializer using `StoragePaths.iosDatabaseURL`.
    public convenience init(paths: StoragePaths) throws {
        try self.init(databaseURL: paths.iosDatabaseURL)
    }

    /// Creates a store without performing any disk or SQLite I/O on the calling thread.
    /// The underlying WAL `DatabasePool` is opened and migrated lazily off the main thread
    /// on the first async query or `warmUp()` call.
    /// A damaged file is renamed and kept, and a new one is started. Any other failure is thrown to the
    /// caller and the next call tries again, so a task that can't be saved never looks saved.
    public init(lazyDatabaseURL: URL) {
        self.writerProvider = LazyDatabaseWriterProvider(lazyDatabaseURL: lazyDatabaseURL)
    }

    /// Convenience lazy initializer using `StoragePaths.iosDatabaseURL` (zero main-thread I/O).
    public convenience init(lazyPaths: StoragePaths) {
        self.init(lazyDatabaseURL: lazyPaths.iosDatabaseURL)
    }

    /// Creates an isolated in-memory database (ideal for fast unit tests).
    public static func inMemory() throws -> GRDBDownloadStore {
        GRDBDownloadStore(dbWriter: try openInMemory())
    }

    private init(dbWriter: any DatabaseWriter) {
        self.writerProvider = LazyDatabaseWriterProvider(eagerWriter: dbWriter)
    }

    /// Eagerly opens and migrates the underlying database off the main thread.
    public func warmUp() async throws {
        _ = try await writerProvider.resolve()
    }

    /// Indicates whether the underlying SQLite writer has been opened yet.
    public var isDatabaseOpened: Bool {
        get async {
            await writerProvider.isOpened
        }
    }

    public enum OpenProblem: Sendable, Equatable {
        /// The old file was damaged and tasks may be missing. It was renamed, and a new one is in use.
        case damagedFileKept
        /// The file could not be opened this time.
        case unavailable
    }

    /// What went wrong with the file, if anything. Opens it when needed.
    /// `.damagedFileKept` is remembered on disk and comes back at every launch until `acknowledgeDamagedFile()`.
    public func openProblem() async -> OpenProblem? {
        do {
            _ = try await writerProvider.resolve()
        } catch {
            Self.logger.error("Task database unavailable: \(error.localizedDescription, privacy: .public)")
            return .unavailable
        }
        guard let url = writerProvider.databaseURL else { return nil }
        return FileManager.default.fileExists(atPath: Self.noticeURL(url).path) ? .damagedFileKept : nil
    }

    /// The user has seen the message about the damaged file.
    public func acknowledgeDamagedFile() async {
        guard let url = writerProvider.databaseURL else { return }
        try? FileManager.default.removeItem(at: Self.noticeURL(url))
    }

    /// Exists while the user still has to be told that the task list was lost.
    private static func noticeURL(_ databaseURL: URL) -> URL {
        URL(fileURLWithPath: databaseURL.path + ".lost-notice")
    }

    /// The new database while it is prepared. It is complete before the damaged one is touched.
    private static func replacementURL(_ databaseURL: URL) -> URL {
        URL(fileURLWithPath: databaseURL.path + ".new")
    }

    /// Opens the database. Only a damaged file is replaced; the tasks that can still be read move along.
    fileprivate static func openOrReplaceDamaged(databaseURL: URL) throws -> DatabasePool {
        let fm = FileManager.default
        if !fm.fileExists(atPath: databaseURL.path), fm.fileExists(atPath: replacementURL(databaseURL).path) {
            try swapInReplacement(databaseURL: databaseURL) // the app stopped halfway through it
        }
        // SQLite can also call a file damaged when one read failed for a moment, so look twice.
        for _ in 1...2 {
            do {
                return try openOnDisk(databaseURL: databaseURL)
            } catch let error as DatabaseError where isDamage(error) {
                logger.error("Task database damaged: \(error.localizedDescription, privacy: .public)")
            }
        }
        try prepareReplacement(databaseURL: databaseURL, tasks: try readableTasks(databaseURL: databaseURL))
        // A damaged file can hide rows without any error, so there is no proof that every task moved along.
        try Data().write(to: noticeURL(databaseURL))
        try swapInReplacement(databaseURL: databaseURL)
        return try openOnDisk(databaseURL: databaseURL)
    }

    /// `SQLITE_IOERR_CORRUPTFS` (8458): the storage itself can't return a page. SQLite turns it into
    /// `SQLITE_CORRUPT` everywhere except in the text of `quick_check`.
    static func isDamage(_ error: DatabaseError) -> Bool {
        error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB
            || error.extendedResultCode == .SQLITE_IOERR_CORRUPTFS
    }

    /// `quick_check` reports a page it could not read as text too, for example "unable to get the page. error code=266".
    /// Such a read can work the next time, so it keeps its own code and `isDamage` decides.
    static func quickCheckError(_ result: String?) -> DatabaseError? {
        guard result != "ok" else { return nil }
        var code = ResultCode.SQLITE_CORRUPT
        if let result, let label = result.range(of: "error code="),
           let number = Int32(result[label.upperBound...].prefix(while: \.isNumber)) {
            code = ResultCode(rawValue: number)
        }
        return DatabaseError(resultCode: code, message: result)
    }

    /// Every task of a damaged file that can still be read. A task can appear twice.
    private static func readableTasks(databaseURL: URL) throws -> [DownloadTaskRow] {
        var tasks: [DownloadTaskRow] = []
        // Reading stops at a damaged page, so read from the other end too.
        for order in ["ASC", "DESC"] {
            do {
                try DatabaseQueue(path: databaseURL.path).read { db in
                    let rows = try Row.fetchCursor(db, sql: "SELECT * FROM downloads ORDER BY rowid \(order)")
                    while let row = try rows.next() {
                        if let task = try? DownloadTaskRow(row: row) { tasks.append(task) }
                    }
                }
            } catch let error as DatabaseError where isDamage(error) || error.resultCode == .SQLITE_ERROR {
                // SQLITE_ERROR: the table itself is gone.
            }
        }
        return tasks
    }

    private static func prepareReplacement(databaseURL: URL, tasks: [DownloadTaskRow]) throws {
        let url = replacementURL(databaseURL)
        for suffix in ["", "-wal", "-shm", "-journal"] where FileManager.default.fileExists(atPath: url.path + suffix) {
            try FileManager.default.removeItem(atPath: url.path + suffix) // an unfinished earlier attempt
        }
        let queue = try DatabaseQueue(path: url.path)
        try migrator.migrate(queue)
        try queue.write { db in
            for task in tasks {
                do {
                    try task.insert(db)
                } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
                    // Already saved: a damaged file can return the same task twice.
                }
            }
            // iOS may still finish downloads that carry chunk ids of the old file, so never hand those out again.
            try db.execute(
                sql: "INSERT INTO sqlite_sequence (name, seq) VALUES ('bg_chunks', ?)",
                arguments: [Int64.random(in: (1 << 40)..<(1 << 52))]
            )
        }
        try queue.close()
    }

    /// The database is renamed before its side files. If the app stops in between, the next launch finds no
    /// database and finishes the job, instead of opening the old one without its newest changes.
    private static func swapInReplacement(databaseURL: URL) throws {
        let fm = FileManager.default
        let kept = databaseURL.path + ".broken-\(UUID().uuidString)"
        for suffix in ["", "-wal", "-shm", "-journal"] where fm.fileExists(atPath: databaseURL.path + suffix) {
            try fm.moveItem(atPath: databaseURL.path + suffix, toPath: kept + suffix)
        }
        var url = URL(fileURLWithPath: kept)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        try fm.moveItem(at: replacementURL(databaseURL), to: databaseURL)
    }

    fileprivate static func openOnDisk(databaseURL: URL) throws -> DatabasePool {
        let directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5.0)
        config.qos = .utility

        let pool = try DatabasePool(path: databaseURL.path, configuration: config)
        // The header can be fine while the rows, an index or another table are damaged. Check before migrating:
        // a damaged list of migrations can make that fail with an error that does not look like damage.
        try pool.read { db in
            if let error = quickCheckError(try String.fetchOne(db, sql: "PRAGMA quick_check(1)")) { throw error }
        }
        try Self.migrator.migrate(pool)
        // A sound file with rows this version can't read, such as one from a newer version, stays in place.
        try pool.read { db in
            let rows = try DownloadTaskRow.fetchCursor(db, sql: "SELECT * FROM downloads")
            while try rows.next() != nil {}
        }

        var excludedURL = databaseURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excludedURL.setResourceValues(values)
        return pool
    }

    fileprivate static func openInMemory() throws -> DatabaseQueue {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.qos = .utility
        let queue = try DatabaseQueue(configuration: config)
        try Self.migrator.migrate(queue)
        return queue
    }

    // MARK: - Schema Migrations (PLAN.md §15.3)

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_downloads_and_bg_chunks") { db in
            try db.execute(sql: """
                CREATE TABLE downloads (
                    id TEXT PRIMARY KEY NOT NULL,
                    media_key TEXT NOT NULL,
                    source_url TEXT NOT NULL,
                    title TEXT NOT NULL,
                    platform TEXT NOT NULL,
                    option_index INTEGER NOT NULL,
                    option_label TEXT NOT NULL,
                    saved_tag TEXT,
                    flags_json TEXT NOT NULL,
                    clip_start REAL,
                    clip_end REAL,
                    pick_indices_json TEXT,
                    status TEXT NOT NULL,
                    held_by_net INTEGER NOT NULL DEFAULT 0,
                    exempt_net INTEGER NOT NULL DEFAULT 0,
                    work_dir TEXT NOT NULL,
                    downloaded_bytes INTEGER NOT NULL DEFAULT 0,
                    total_bytes INTEGER,
                    saved_uri TEXT,
                    saved_where TEXT,
                    note TEXT,
                    error_message TEXT,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX idx_downloads_status_created ON downloads(status, created_at DESC);

                CREATE TABLE bg_chunks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    task_id TEXT NOT NULL REFERENCES downloads(id) ON DELETE CASCADE,
                    stream_index INTEGER NOT NULL,
                    part_path TEXT NOT NULL,
                    start_offset INTEGER NOT NULL,
                    end_offset INTEGER NOT NULL,
                    state TEXT NOT NULL,
                    local_file TEXT,
                    session_task_id INTEGER,
                    retry_count INTEGER NOT NULL DEFAULT 0,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX idx_bg_chunks_task_state ON bg_chunks(task_id, state);
                """)
        }
        migrator.registerMigration("v2_downloads_option_resolution") { db in
            try db.execute(sql: "ALTER TABLE downloads ADD COLUMN option_resolution INTEGER;")
        }
        return migrator
    }

    // MARK: - DownloadStore (downloads)

    public func fetchAllTasks() async throws -> [DownloadTaskRecord] {
        let dbWriter = try await writerProvider.resolve()
        return try await dbWriter.read { db in
            let rows = try DownloadTaskRow.fetchAll(
                db,
                sql: "SELECT * FROM downloads ORDER BY created_at DESC"
            )
            return rows.map { $0.toDomain() }
        }
    }

    public func fetchTask(id: String) async throws -> DownloadTaskRecord? {
        let dbWriter = try await writerProvider.resolve()
        return try await dbWriter.read { db in
            try DownloadTaskRow.fetchOne(
                db,
                sql: "SELECT * FROM downloads WHERE id = ?",
                arguments: [id]
            )?.toDomain()
        }
    }

    public func upsertTask(_ record: DownloadTaskRecord) async throws {
        let dbWriter = try await writerProvider.resolve()
        let row = DownloadTaskRow(from: record)
        try await dbWriter.write { db in
            try row.save(db)
        }
    }

    public func deleteTask(id: String) async throws {
        let dbWriter = try await writerProvider.resolve()
        try await dbWriter.write { db in
            try db.execute(sql: "DELETE FROM downloads WHERE id = ?", arguments: [id])
        }
    }

    public func resetInterruptedTasksToPaused() async throws -> [DownloadTaskRecord] {
        try await recoverTasks(includeUnchanged: false)
    }

    public func recoverTaskSnapshot() async throws -> [DownloadTaskRecord] {
        try await recoverTasks(includeUnchanged: true)
    }

    private func recoverTasks(includeUnchanged: Bool) async throws -> [DownloadTaskRecord] {
        let dbWriter = try await writerProvider.resolve()
        return try await dbWriter.write { db in
            let rows = try DownloadTaskRow.fetchAll(
                db,
                sql: "SELECT * FROM downloads ORDER BY created_at DESC"
            )
            var result: [DownloadTaskRecord] = []
            if includeUnchanged { result.reserveCapacity(rows.count) }
            // Use the same timestamp precision as a subsequent SQLite read.
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970)
            for row in rows {
                let record = row.toDomain()
                let hasSavedURI = !(record.savedURI ?? "").isEmpty
                let nextStatus = DownloadStateMachine.statusAfterAppRestart(
                    from: record.status,
                    hasSavedURI: hasSavedURI
                )
                if nextStatus != record.status {
                    let updated = record.updating(status: nextStatus, updatedAt: now)
                    try DownloadTaskRow(from: updated).save(db)
                    result.append(updated)
                } else if includeUnchanged {
                    result.append(record)
                }
            }
            return result
        }
    }

    // MARK: - DownloadStore (bg_chunks)

    public func insertChunks(_ chunks: [BackgroundChunkRecord]) async throws {
        guard !chunks.isEmpty else { return }
        let dbWriter = try await writerProvider.resolve()
        try await dbWriter.write { db in
            for chunk in chunks {
                var row = BackgroundChunkRow(from: chunk)
                try row.insert(db)
            }
        }
    }

    public func replaceChunks(
        taskID: String,
        with chunks: [BackgroundChunkRecord]
    ) async throws -> [BackgroundChunkRecord] {
        let dbWriter = try await writerProvider.resolve()
        return try await dbWriter.write { db in
            try db.execute(sql: "DELETE FROM bg_chunks WHERE task_id = ?", arguments: [taskID])
            var inserted: [BackgroundChunkRecord] = []
            inserted.reserveCapacity(chunks.count)
            for chunk in chunks {
                var row = BackgroundChunkRow(from: chunk)
                row.id = nil
                row.task_id = taskID
                try row.insert(db)
                inserted.append(row.toDomain())
            }
            return inserted
        }
    }

    public func markChunkDownloading(chunkID: Int64, sessionTaskIdentifier: Int) async throws {
        let dbWriter = try await writerProvider.resolve()
        let now = Date().timeIntervalSince1970
        try await dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE bg_chunks
                    SET state = ?, session_task_id = ?, updated_at = ?
                    WHERE id = ?
                    """,
                arguments: [BackgroundChunkState.downloading.rawValue, sessionTaskIdentifier, now, chunkID]
            )
        }
    }

    public func markChunksDownloading(
        _ updates: [(chunkID: Int64, sessionTaskIdentifier: Int)]
    ) async throws {
        guard !updates.isEmpty else { return }
        let dbWriter = try await writerProvider.resolve()
        let now = Date().timeIntervalSince1970
        try await dbWriter.write { db in
            for update in updates {
                try db.execute(
                    sql: """
                        UPDATE bg_chunks
                        SET state = ?, session_task_id = ?, updated_at = ?
                        WHERE id = ?
                        """,
                    arguments: [
                        BackgroundChunkState.downloading.rawValue,
                        update.sessionTaskIdentifier,
                        now,
                        update.chunkID
                    ]
                )
            }
        }
    }

    public func markChunkCompleted(chunkID: Int64, localFilePath: String) async throws {
        let dbWriter = try await writerProvider.resolve()
        let now = Date().timeIntervalSince1970
        try await dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE bg_chunks
                    SET state = ?, local_file = ?, updated_at = ?
                    WHERE id = ?
                    """,
                arguments: [BackgroundChunkState.completed.rawValue, localFilePath, now, chunkID]
            )
        }
    }

    public func markChunkFlushedToPart(chunkID: Int64) async throws {
        let dbWriter = try await writerProvider.resolve()
        let now = Date().timeIntervalSince1970
        try await dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE bg_chunks
                    SET state = ?, local_file = NULL, updated_at = ?
                    WHERE id = ?
                    """,
                arguments: [BackgroundChunkState.completed.rawValue, now, chunkID]
            )
        }
    }

    public func markChunkFailed(chunkID: Int64) async throws {
        let dbWriter = try await writerProvider.resolve()
        let now = Date().timeIntervalSince1970
        try await dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE bg_chunks
                    SET state = ?, retry_count = retry_count + 1, updated_at = ?
                    WHERE id = ?
                    """,
                arguments: [BackgroundChunkState.failed.rawValue, now, chunkID]
            )
        }
    }

    public func fetchChunks(taskID: String, states: Set<BackgroundChunkState>?) async throws -> [BackgroundChunkRecord] {
        let dbWriter = try await writerProvider.resolve()
        return try await dbWriter.read { db in
            let rows: [BackgroundChunkRow]
            if let states, !states.isEmpty {
                let rawStates = states.map(\.rawValue).sorted()
                let placeholders = Array(repeating: "?", count: rawStates.count).joined(separator: ",")
                var arguments: [any DatabaseValueConvertible] = [taskID]
                arguments.append(contentsOf: rawStates)
                rows = try BackgroundChunkRow.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM bg_chunks
                        WHERE task_id = ? AND state IN (\(placeholders))
                        ORDER BY stream_index ASC, start_offset ASC, id ASC
                        """,
                    arguments: StatementArguments(arguments)
                )
            } else if states != nil {
                rows = []
            } else {
                rows = try BackgroundChunkRow.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM bg_chunks
                        WHERE task_id = ?
                        ORDER BY stream_index ASC, start_offset ASC, id ASC
                        """,
                    arguments: [taskID]
                )
            }
            return rows.map { $0.toDomain() }
        }
    }

    public func markChunksReconciled(chunkIDs: [Int64]) async throws {
        guard !chunkIDs.isEmpty else { return }
        let dbWriter = try await writerProvider.resolve()
        let now = Date().timeIntervalSince1970
        try await dbWriter.write { db in
            let placeholders = Array(repeating: "?", count: chunkIDs.count).joined(separator: ",")
            var arguments: [any DatabaseValueConvertible] = [BackgroundChunkState.reconciled.rawValue, now]
            arguments.append(contentsOf: chunkIDs)
            try db.execute(
                sql: "UPDATE bg_chunks SET state = ?, updated_at = ? WHERE id IN (\(placeholders))",
                arguments: StatementArguments(arguments)
            )
        }
    }

    public func deleteChunks(taskID: String) async throws {
        let dbWriter = try await writerProvider.resolve()
        try await dbWriter.write { db in
            try db.execute(sql: "DELETE FROM bg_chunks WHERE task_id = ?", arguments: [taskID])
        }
    }

    // MARK: - Additional Helpers

    /// Returns distinct `task_id` values that have chunks in any of the given states.
    public func fetchTaskIDsWithChunks(states: Set<BackgroundChunkState>) async throws -> [String] {
        guard !states.isEmpty else { return [] }
        let dbWriter = try await writerProvider.resolve()
        let rawStates = states.map(\.rawValue).sorted()
        return try await dbWriter.read { db in
            let placeholders = Array(repeating: "?", count: rawStates.count).joined(separator: ",")
            return try String.fetchAll(
                db,
                sql: "SELECT DISTINCT task_id FROM bg_chunks WHERE state IN (\(placeholders))",
                arguments: StatementArguments(rawStates)
            )
        }
    }

    /// Reads the current SQLite journal mode (for WAL verification in tests).
    public func journalMode() async throws -> String {
        let dbWriter = try await writerProvider.resolve()
        return try await dbWriter.read { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
        }
    }

    /// Reads applied GRDB migration identifiers in execution order (for zero-migration verification in tests).
    public func appliedMigrations() async throws -> [String] {
        let dbWriter = try await writerProvider.resolve()
        return try await dbWriter.read { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid ASC")
        }
    }
}

private actor LazyDatabaseWriterProvider {
    private var writer: (any DatabaseWriter)?
    nonisolated let databaseURL: URL?
    private var openingTask: Task<DatabasePool, Error>?

    init(eagerWriter: any DatabaseWriter) {
        self.writer = eagerWriter
        self.databaseURL = nil
    }

    init(lazyDatabaseURL: URL) {
        self.writer = nil
        self.databaseURL = lazyDatabaseURL
    }

    var isOpened: Bool {
        writer != nil
    }

    func resolve() async throws -> any DatabaseWriter {
        if let writer {
            return writer
        }
        if let openingTask {
            return try await openingTask.value
        }
        guard let databaseURL else {
            let mem = try GRDBDownloadStore.openInMemory()
            self.writer = mem
            return mem
        }
        let task = Task.detached(priority: .utility) {
            try GRDBDownloadStore.openOrReplaceDamaged(databaseURL: databaseURL)
        }
        openingTask = task
        do {
            let resolved = try await task.value
            self.writer = resolved
            self.openingTask = nil
            return resolved
        } catch {
            self.openingTask = nil
            throw error
        }
    }
}

// MARK: - GRDB Row Records

private struct DownloadTaskRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "downloads"

    var id: String
    var media_key: String
    var source_url: String
    var title: String
    var platform: String
    var option_index: Int
    var option_label: String
    var saved_tag: String?
    var option_resolution: Int?
    var flags_json: String
    var clip_start: Double?
    var clip_end: Double?
    var pick_indices_json: String?
    var status: String
    var held_by_net: Int
    var exempt_net: Int
    var work_dir: String
    var downloaded_bytes: Int64
    var total_bytes: Int64?
    var saved_uri: String?
    var saved_where: String?
    var note: String?
    var error_message: String?
    var created_at: Double
    var updated_at: Double

    init(from record: DownloadTaskRecord) {
        self.id = record.id
        self.media_key = record.mediaKey
        self.source_url = record.sourceURL
        self.title = record.title
        self.platform = record.platform
        self.option_index = record.optionIndex
        self.option_label = record.optionLabel
        self.saved_tag = record.savedTag
        self.option_resolution = record.optionResolution
        self.flags_json = Self.encodeJSON(record.flags) ?? "{}"
        self.clip_start = record.clipRange?.start
        self.clip_end = record.clipRange?.end
        self.pick_indices_json = record.pickedImageIndices.flatMap(Self.encodeJSON)
        self.status = record.status.rawValue
        self.held_by_net = record.heldByNetwork ? 1 : 0
        self.exempt_net = record.exemptFromNetworkGuard ? 1 : 0
        self.work_dir = record.workDirectory
        self.downloaded_bytes = record.downloadedBytes
        self.total_bytes = record.totalBytes
        self.saved_uri = record.savedURI
        self.saved_where = record.savedWhere
        self.note = record.note
        self.error_message = record.errorMessage
        self.created_at = record.createdAt.timeIntervalSince1970
        self.updated_at = record.updatedAt.timeIntervalSince1970
    }

    func toDomain() -> DownloadTaskRecord {
        let flags = Self.decodeJSON(DownloadFlags.self, from: flags_json) ?? DownloadFlags()
        let clipRange: TimeRangeSeconds? = {
            if let start = clip_start, let end = clip_end {
                return TimeRangeSeconds(start: start, end: end)
            }
            return nil
        }()
        let picked = pick_indices_json.flatMap { Self.decodeJSON([Int].self, from: $0) }
        return DownloadTaskRecord(
            id: id,
            title: title,
            platform: platform,
            optionLabel: option_label,
            status: DownloadStatus(rawValue: status) ?? .paused,
            flags: flags,
            errorMessage: error_message,
            createdAt: Date(timeIntervalSince1970: created_at),
            mediaKey: media_key,
            sourceURL: source_url,
            optionIndex: option_index,
            savedTag: saved_tag,
            clipRange: clipRange,
            pickedImageIndices: picked,
            heldByNetwork: held_by_net != 0,
            exemptFromNetworkGuard: exempt_net != 0,
            workDirectory: work_dir,
            downloadedBytes: downloaded_bytes,
            totalBytes: total_bytes,
            savedURI: saved_uri,
            savedWhere: saved_where,
            note: note,
            updatedAt: Date(timeIntervalSince1970: updated_at),
            optionResolution: option_resolution
        )
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from raw: String) -> T? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

private struct BackgroundChunkRow: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "bg_chunks"

    var id: Int64?
    var task_id: String
    var stream_index: Int
    var part_path: String
    var start_offset: Int64
    var end_offset: Int64
    var state: String
    var local_file: String?
    var session_task_id: Int?
    var retry_count: Int
    var updated_at: Double

    init(from record: BackgroundChunkRecord) {
        self.id = record.id > 0 ? record.id : nil
        self.task_id = record.taskID
        self.stream_index = record.streamIndex
        self.part_path = record.partFilePath
        self.start_offset = record.startOffset
        self.end_offset = record.endOffset
        self.state = record.state.rawValue
        self.local_file = record.localFilePath
        self.session_task_id = record.sessionTaskIdentifier
        self.retry_count = record.retryCount
        self.updated_at = record.updatedAt.timeIntervalSince1970
    }

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }

    func toDomain() -> BackgroundChunkRecord {
        BackgroundChunkRecord(
            id: id ?? 0,
            taskID: task_id,
            streamIndex: stream_index,
            partFilePath: part_path,
            startOffset: start_offset,
            endOffset: end_offset,
            state: BackgroundChunkState(rawValue: state) ?? .pending,
            localFilePath: local_file,
            sessionTaskIdentifier: session_task_id,
            retryCount: retry_count,
            updatedAt: Date(timeIntervalSince1970: updated_at)
        )
    }
}
