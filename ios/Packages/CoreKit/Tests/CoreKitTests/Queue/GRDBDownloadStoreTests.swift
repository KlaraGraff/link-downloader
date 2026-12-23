import SQLite3
import XCTest
@testable import CoreKit

final class GRDBDownloadStoreTests: XCTestCase {
    func testOnDiskWALModeExclusionAndSchemaMigration() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-GRDB-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("ios.sqlite", isDirectory: false)
        let store = try GRDBDownloadStore(databaseURL: dbURL)

        let mode = try await store.journalMode()
        XCTAssertEqual(mode.lowercased(), "wal")

        let resourceValues = try dbURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        let record = DownloadTaskRecord(
            id: "task-1",
            title: "测试视频 4K",
            platform: "B站",
            optionLabel: "4K HDR",
            status: .running,
            flags: DownloadFlags(subtitles: true, cover: true, danmaku: true, uploadToCloud: false, danmakuFPS: 120, danmakuAreaPercent: 50),
            mediaKey: "BiliBili:BV1xx",
            sourceURL: "https://www.bilibili.com/video/BV1xx",
            optionIndex: 2,
            savedTag: "4K",
            clipRange: TimeRangeSeconds(start: 12.5, end: 45.0),
            pickedImageIndices: [1, 3, 5],
            heldByNetwork: true,
            exemptFromNetworkGuard: false,
            workDirectory: "/work/task-1",
            downloadedBytes: 1024,
            totalBytes: 4096,
            savedURI: nil,
            savedWhere: nil,
            note: "已降级清晰度"
        )

        try await store.upsertTask(record)
        let fetched = try await store.fetchTask(id: "task-1")
        XCTAssertEqual(fetched?.id, record.id)
        XCTAssertEqual(fetched?.mediaKey, record.mediaKey)
        XCTAssertEqual(fetched?.flags, record.flags)
        XCTAssertEqual(fetched?.clipRange, record.clipRange)
        XCTAssertEqual(fetched?.pickedImageIndices, [1, 3, 5])
        XCTAssertEqual(fetched?.heldByNetwork, true)
        XCTAssertEqual(fetched?.downloadedBytes, 1024)
        XCTAssertEqual(fetched?.totalBytes, 4096)
        XCTAssertEqual(fetched?.note, "已降级清晰度")
    }

    func testRestartRecoveryMapsInterruptedStatusesAccurately() async throws {
        let store = try GRDBDownloadStore.inMemory()
        let now = Date()

        let tasks: [DownloadTaskRecord] = [
            DownloadTaskRecord(id: "t-queued", title: "Q", platform: "B站", optionLabel: "1080P", status: .queued, createdAt: now.addingTimeInterval(-60)),
            DownloadTaskRecord(id: "t-running", title: "R", platform: "B站", optionLabel: "1080P", status: .running, createdAt: now.addingTimeInterval(-50)),
            DownloadTaskRecord(id: "t-merging", title: "M", platform: "B站", optionLabel: "1080P", status: .merging, createdAt: now.addingTimeInterval(-40)),
            DownloadTaskRecord(id: "t-saving", title: "S", platform: "B站", optionLabel: "1080P", status: .saving, createdAt: now.addingTimeInterval(-30)),
            DownloadTaskRecord(id: "t-finishing-saved", title: "FS", platform: "B站", optionLabel: "1080P", status: .finishing, createdAt: now.addingTimeInterval(-20), savedURI: "photos://abc"),
            DownloadTaskRecord(id: "t-finishing-nosave", title: "FN", platform: "B站", optionLabel: "1080P", status: .finishing, createdAt: now.addingTimeInterval(-10), savedURI: nil),
            DownloadTaskRecord(id: "t-done", title: "D", platform: "B站", optionLabel: "1080P", status: .done, createdAt: now, savedURI: "photos://done"),
            DownloadTaskRecord(id: "t-failed", title: "F", platform: "B站", optionLabel: "1080P", status: .failed, errorMessage: "网络超时", createdAt: now.addingTimeInterval(-5))
        ]
        for task in tasks {
            try await store.upsertTask(task)
        }

        let changed = try await store.resetInterruptedTasksToPaused()
        XCTAssertEqual(changed.count, 6)

        let byID = Dictionary(uniqueKeysWithValues: try await store.fetchAllTasks().map { ($0.id, $0) })
        XCTAssertEqual(byID["t-queued"]?.status, .paused)
        XCTAssertEqual(byID["t-running"]?.status, .paused)
        XCTAssertEqual(byID["t-merging"]?.status, .paused)
        XCTAssertEqual(byID["t-saving"]?.status, .paused)
        XCTAssertEqual(byID["t-finishing-saved"]?.status, .done)
        XCTAssertEqual(byID["t-finishing-nosave"]?.status, .paused)
        XCTAssertEqual(byID["t-done"]?.status, .done)
        XCTAssertEqual(byID["t-failed"]?.status, .failed)
    }

    func testRecoverySnapshotMatchesPersistedOrderAndPreservesPendingTransfer() async throws {
        let store = try GRDBDownloadStore.inMemory()
        let cases: [(String, DownloadStatus, String?)] = [
            ("running", .running, nil), ("saved", .finishing, "photos://asset"),
            ("empty", .finishing, ""), ("missing", .finishing, nil),
            ("background", .backgroundDownloading, nil), ("complete", .done, "files://output")
        ]
        for (index, item) in cases.enumerated() {
            let (id, status, uri) = item
            try await store.upsertTask(DownloadTaskRecord(
                id: id, title: "Same title", platform: "Local", optionLabel: "720p", status: status,
                createdAt: Date(timeIntervalSince1970: Double(index)), mediaKey: "media-\(id)",
                workDirectory: "/work/\(id)", downloadedBytes: 12, savedURI: uri
            ))
        }
        try await store.insertChunks([
            BackgroundChunkRecord(taskID: "background", streamIndex: 0, partFilePath: "/work/background/v.part",
                                  startOffset: 12, endOffset: 32, state: .pending)
        ])
        let pending = try await store.fetchChunks(taskID: "background", states: nil)
        let snapshot = try await store.recoverTaskSnapshot()
        XCTAssertEqual(snapshot.map(\.id), cases.reversed().map { $0.0 })
        XCTAssertEqual(snapshot.map(\.status), [.done, .paused, .paused, .paused, .done, .paused])
        XCTAssertEqual(snapshot.map(\.mediaKey), snapshot.map { "media-\($0.id)" })
        XCTAssertEqual(snapshot.map(\.savedURI), cases.reversed().map { $0.2 })
        let persisted = try await store.fetchAllTasks()
        let chunks = try await store.fetchChunks(taskID: "background", states: nil)
        XCTAssertEqual(snapshot, persisted)
        XCTAssertEqual(chunks, pending)
        let unchanged = try await store.recoverTaskSnapshot()
        XCTAssertEqual(unchanged, snapshot)
        let changed = try await store.resetInterruptedTasksToPaused()
        XCTAssertTrue(changed.isEmpty)
    }

    func testFailedRecoveryRollsBackAndQueueReadsOriginalRecords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths(applicationSupport: root, documents: root, caches: root)
        let store = try GRDBDownloadStore(paths: paths)
        for index in 1...2 {
            try await store.upsertTask(DownloadTaskRecord(
                id: String(index), title: "Task", platform: "Local", optionLabel: "720p",
                status: .running, createdAt: Date(timeIntervalSince1970: Double(index))
            ))
        }
        let original = try await store.fetchAllTasks()
        // Fail the second update so the first must roll back with it.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(paths.iosDatabaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TRIGGER fail_reset BEFORE UPDATE ON downloads WHEN OLD.id = '1'
            BEGIN SELECT RAISE(ABORT, 'reset failed'); END;
            """, nil, nil, nil), SQLITE_OK)
        do {
            _ = try await store.recoverTaskSnapshot()
            XCTFail("Expected recovery to throw")
        } catch {
            XCTAssertTrue(String(describing: error).contains("reset failed"))
        }
        let persisted = try await store.fetchAllTasks()
        XCTAssertEqual(persisted, original)
        let queue = LiveDownloadQueue(
            store: store, progressStore: LiveProgressStore(), pythonRuntime: FakePythonRuntime(),
            mediaSaver: FakeMediaSaver(), library: FakeLibrary(), backgroundTransfer: FakeBackgroundTransfer(),
            netGuard: FakeNetGuard(), preferencesStore: FakePreferencesStore(), paths: paths,
            postProcessor: .passthrough, notifier: NoopNotifier()
        )
        await queue.recoverAfterLaunch()
        let loaded = await queue.tasks()
        XCTAssertEqual(loaded, original)
    }

    func testBackgroundChunksLifecycleAndCascadeDelete() async throws {
        let store = try GRDBDownloadStore.inMemory()
        let task = DownloadTaskRecord(id: "task-bg", title: "BG", platform: "YouTube", optionLabel: "1080P", status: .running)
        try await store.upsertTask(task)

        try await store.insertChunks([
            BackgroundChunkRecord(taskID: "task-bg", streamIndex: 0, partFilePath: "/work/v.part", startOffset: 0, endOffset: 1000, state: .pending),
            BackgroundChunkRecord(taskID: "task-bg", streamIndex: 0, partFilePath: "/work/v.part", startOffset: 1000, endOffset: 2000, state: .pending)
        ])

        let pending = try await store.fetchChunks(taskID: "task-bg", states: [.pending])
        XCTAssertEqual(pending.count, 2)
        XCTAssertGreaterThan(pending[0].id, 0)
        XCTAssertGreaterThan(pending[1].id, pending[0].id)

        try await store.markChunkDownloading(chunkID: pending[0].id, sessionTaskIdentifier: 42)
        let downloading = try await store.fetchChunks(taskID: "task-bg", states: [.downloading])
        XCTAssertEqual(downloading.count, 1)
        XCTAssertEqual(downloading[0].sessionTaskIdentifier, 42)

        try await store.markChunkCompleted(chunkID: pending[0].id, localFilePath: "/work/bg/c0.bin")
        try await store.markChunkFailed(chunkID: pending[1].id)
        try await store.markChunkFailed(chunkID: pending[1].id)

        let failed = try await store.fetchChunks(taskID: "task-bg", states: [.failed])
        XCTAssertEqual(failed.count, 1)
        XCTAssertEqual(failed[0].retryCount, 2)

        let taskIDsWithCompleted = try await store.fetchTaskIDsWithChunks(states: [.completed])
        XCTAssertEqual(taskIDsWithCompleted, ["task-bg"])

        try await store.markChunksReconciled(chunkIDs: [pending[0].id])
        let reconciled = try await store.fetchChunks(taskID: "task-bg", states: [.reconciled])
        XCTAssertEqual(reconciled.count, 1)

        // Deleting parent task cascades deletion to `bg_chunks`.
        try await store.deleteTask(id: "task-bg")
        let remaining = try await store.fetchChunks(taskID: "task-bg", states: nil)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testLazyStoreDefersDiskIOUntilFirstAsyncOperation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreKit-GRDB-Lazy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("ios.sqlite", isDirectory: false)
        let store = GRDBDownloadStore(lazyDatabaseURL: dbURL)

        // Init must perform zero directory creation or SQLite file opening.
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbURL.path))
        let openedBeforeQuery = await store.isDatabaseOpened
        XCTAssertFalse(openedBeforeQuery)

        // First async query opens, migrates, sets WAL & backup exclusion off the main thread.
        let initialTasks = try await store.fetchAllTasks()
        XCTAssertTrue(initialTasks.isEmpty)
        let openedAfterQuery = await store.isDatabaseOpened
        XCTAssertTrue(openedAfterQuery)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbURL.path))

        let mode = try await store.journalMode()
        XCTAssertEqual(mode.lowercased(), "wal")
        let resourceValues = try dbURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)
    }

    func testDamagedDatabaseIsKeptAndNewTasksArePersisted() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("ios.sqlite")
        let damaged = Data(repeating: 0x41, count: 8192)
        try damaged.write(to: url)

        let store = GRDBDownloadStore(lazyDatabaseURL: url)
        try await store.upsertTask(DownloadTaskRecord(
            id: "new", title: "新任务", platform: "B站", optionLabel: "1080P", status: .paused))

        let problem = await store.openProblem()
        XCTAssertEqual(problem, .damagedFileKept)

        let reopened = GRDBDownloadStore(lazyDatabaseURL: url)
        let reminder = await reopened.openProblem()
        XCTAssertEqual(reminder, .damagedFileKept, "told again until the user has seen it")
        await reopened.acknowledgeDamagedFile()
        let none = await reopened.openProblem()
        XCTAssertNil(none)
        let ids = try await reopened.fetchAllTasks().map(\.id)
        XCTAssertEqual(ids, ["new"])
        XCTAssertEqual(try keptDatabases(dir).map { try Data(contentsOf: $0) }, [damaged])
    }

    func testUnavailableDatabaseReportsErrorAndRecovers() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // A file where the folder should be: the database can't be opened, but nothing is damaged.
        let dir = root.appendingPathComponent("blocked")
        try Data("x".utf8).write(to: dir)
        let store = GRDBDownloadStore(lazyDatabaseURL: dir.appendingPathComponent("ios.sqlite"))
        let task = DownloadTaskRecord(id: "a", title: "A", platform: "B站", optionLabel: "1080P", status: .paused)
        do {
            try await store.upsertTask(task)
            XCTFail("A task that can't be saved must not look saved")
        } catch {}
        let problem = await store.openProblem()
        XCTAssertEqual(problem, .unavailable)
        XCTAssertEqual(try Data(contentsOf: dir), Data("x".utf8))

        try fm.removeItem(at: dir)
        try await store.upsertTask(task)
        let ids = try await store.fetchAllTasks().map(\.id)
        XCTAssertEqual(ids, ["a"])
    }

    func testInterruptedReplacementIsFinished() async throws {
        let (dir, url) = try await makeStoredTask()
        // The app stopped after the damaged database was renamed: the new one is ready, side files are left over.
        try FileManager.default.moveItem(atPath: url.path, toPath: url.path + ".new")
        for suffix in ["-wal", "-shm", "-journal"] {
            try Data(suffix.utf8).write(to: URL(fileURLWithPath: url.path + suffix))
        }
        let ids = try await GRDBDownloadStore(lazyDatabaseURL: url).fetchAllTasks().map(\.id)
        XCTAssertEqual(ids, ["a"])
        let sideFiles = try keptFiles(dir).map { try String(contentsOf: $0, encoding: .utf8) }
        XCTAssertEqual(sideFiles.sorted(), ["-journal", "-shm", "-wal"])
    }

    /// The task rows are fine, so damage elsewhere must not cost the list, nor block new tasks.
    func testDamageOutsideTheTaskRowsKeepsTheTasks() async throws {
        for name in ["bg_chunks", "idx_downloads_status_created", "sqlite_autoindex_downloads_1"] {
            let (dir, url) = try await makeStoredTask()
            try damage(name, in: url)

            let store = GRDBDownloadStore(lazyDatabaseURL: url)
            let problem = await store.openProblem()
            XCTAssertEqual(problem, .damagedFileKept, name)
            try await store.upsertTask(DownloadTaskRecord(
                id: "b", title: "B", platform: "B站", optionLabel: "1080P", status: .paused))
            let ids = try await store.fetchAllTasks().map(\.id)
            XCTAssertEqual(Set(ids), ["a", "b"], name)
            XCTAssertEqual(try keptDatabases(dir).count, 1, name)

            // iOS may still finish downloads that carry ids from the old file.
            let chunks = try await store.replaceChunks(taskID: "b", with: [BackgroundChunkRecord(
                id: 0, taskID: "b", streamIndex: 0, partFilePath: "p", startOffset: 0, endOffset: 4, state: .pending)])
            XCTAssertGreaterThan(try XCTUnwrap(chunks.first).id, 1 << 40, name)
        }
    }

    /// One bad row must not block the others, and the user has to hear about it.
    func testBadTaskRowsDoNotCostTheOthers() async throws {
        for kind in ["value", "duplicate", "page", "hidden", "migrations", "empty migrations"] {
            let (dir, url) = try await makeStoredTask()
            do {
                let store = GRDBDownloadStore(lazyDatabaseURL: url)
                for index in 0..<60 {
                    try await store.upsertTask(DownloadTaskRecord(
                        id: "t\(index)", title: String(repeating: "T", count: 300), platform: "B站",
                        optionLabel: "1080P", status: .paused))
                }
            }
            _ = number("PRAGMA wal_checkpoint(TRUNCATE)", in: url)
            if kind == "value" {
                // An empty value where the table does not allow one. In the record of t5, the type of the empty
                // `media_key` changes from "text, 0 bytes" (13) to NULL (0). Before it: header size, type of the id.
                var data = try Data(contentsOf: url)
                let id = Data("t5".utf8)
                let records = (0..<(data.count - 256)).filter {
                    guard data[$0 + 1] == 17, data[$0 + 2] == 13 else { return false }
                    let values = $0 + Int(data[$0])
                    return data[values] == id[0] && data[values + 1] == id[1]
                }
                XCTAssertEqual(records.count, 1)
                data[try XCTUnwrap(records.first) + 2] = 0
                try data.write(to: url)
            } else if kind == "migrations" {
                try damage("grdb_migrations", in: url)
            } else if kind == "empty migrations" {
                // The end of the page, which holds the rows, is zero. They come back as empty values.
                let size = number("PRAGMA page_size", in: url)
                let page = number("SELECT rootpage FROM sqlite_master WHERE name = 'grdb_migrations'", in: url)
                var data = try Data(contentsOf: url)
                data.replaceSubrange((page * size - 512)..<(page * size), with: Data(count: 512))
                try data.write(to: url)
            } else if kind == "hidden" {
                // An outdated root page: SQLite reads fewer rows and reports no error.
                let size = number("PRAGMA page_size", in: url)
                let root = (number("SELECT rootpage FROM sqlite_master WHERE name = 'downloads'", in: url) - 1) * size
                var data = try Data(contentsOf: url)
                XCTAssertEqual(data[root], 0x05)
                let cells = Int(data[root + 3]) << 8 | Int(data[root + 4])
                XCTAssertGreaterThan(cells, 1)
                data[root + 4] = UInt8(cells - 1)
                try data.write(to: url)
            } else {
                // Leaf pages of the task table hold the long titles. Overwrite one in the middle.
                let size = number("PRAGMA page_size", in: url)
                var data = try Data(contentsOf: url)
                let title = Data(String(repeating: "T", count: 300).utf8)
                let leaves = (1..<(data.count / size)).map { $0 * size }.filter {
                    data[$0] == 0x0D && data.subdata(in: $0..<($0 + size)).range(of: title) != nil
                }
                XCTAssertGreaterThan(leaves.count, 2)
                let (first, middle) = (leaves[0], leaves[leaves.count / 2])
                data.replaceSubrange(middle..<(middle + size), with: kind == "duplicate"
                    ? data.subdata(in: first..<(first + size)) : Data(repeating: 0xFF, count: size))
                try data.write(to: url)
            }

            let store = GRDBDownloadStore(lazyDatabaseURL: url)
            let problem = await store.openProblem()
            XCTAssertEqual(problem, .damagedFileKept, kind)
            let ids = Set(try await store.fetchAllTasks().map(\.id))
            XCTAssertGreaterThan(ids.count, 40, kind)
            XCTAssertEqual(ids.count == 61, kind.hasSuffix("migrations"), kind)
            XCTAssertTrue(ids.isSuperset(of: ["a", "t59"]), "the oldest and the newest task, \(kind)")
            XCTAssertEqual(try keptDatabases(dir).count, 1, kind)
        }
    }

    func testSoundFileFromANewerVersionIsNeverReplaced() async throws {
        let (dir, url) = try await makeStoredTask()
        execute("""
            ALTER TABLE downloads ADD COLUMN later TEXT;
            UPDATE downloads SET status = 'later_status', flags_json = '{"later":1}', option_label = 'later'
            """, in: url)
        let readable = GRDBDownloadStore(lazyDatabaseURL: url)
        let none = await readable.openProblem()
        XCTAssertNil(none)
        let ids = try await readable.fetchAllTasks().map(\.id)
        XCTAssertEqual(ids, ["a"])

        // A column this version needs is gone: an error, but the file stays.
        execute("ALTER TABLE downloads RENAME COLUMN media_key TO later_key", in: url)
        let problem = await GRDBDownloadStore(lazyDatabaseURL: url).openProblem()
        XCTAssertEqual(problem, .unavailable)
        XCTAssertTrue(try keptFiles(dir).isEmpty)
        XCTAssertEqual(number("SELECT count(*) FROM downloads", in: url), 1)
    }

    func testUnreadablePageDuringTheCheckIsNotDamage() {
        let check = GRDBDownloadStore.quickCheckError
        XCTAssertNil(check("ok"))
        XCTAssertEqual(check("Tree 4 page 9: unable to get the page. error code=266")?.resultCode, .SQLITE_IOERR)
        XCTAssertEqual(check("Tree 4 page 9: unable to get the page. error code=11")?.resultCode, .SQLITE_CORRUPT)
        XCTAssertEqual(check("Page 15: never used")?.resultCode, .SQLITE_CORRUPT)
        XCTAssertEqual(check(nil)?.resultCode, .SQLITE_CORRUPT)
    }

    /// Otherwise a page that can never be read again would lock the task list at every launch.
    func testPageTheStorageCannotReturnIsDamage() throws {
        for (code, isDamage) in [(8458, true), (11, true), (266, false), (10, false), (522, false)] {
            let text = "Tree 4 page 9: unable to get the page. error code=\(code)"
            let error = try XCTUnwrap(GRDBDownloadStore.quickCheckError(text))
            XCTAssertEqual(GRDBDownloadStore.isDamage(error), isDamage, "\(code)")
        }
    }

    private func makeStoredTask() async throws -> (dir: URL, url: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ios.sqlite")
        try await GRDBDownloadStore(lazyDatabaseURL: url).upsertTask(DownloadTaskRecord(
            id: "a", title: "A", platform: "B站", optionLabel: "1080P", status: .paused))
        _ = number("PRAGMA wal_checkpoint(TRUNCATE)", in: url)
        return (dir, url)
    }

    private func keptFiles(_ dir: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("ios.sqlite.broken-") }
    }

    /// Without the side files: Apple's SQLite leaves `-wal` and `-shm` behind when a database is closed.
    private func keptDatabases(_ dir: URL) throws -> [URL] {
        try keptFiles(dir).filter { file in
            !["-wal", "-shm", "-journal"].contains { file.lastPathComponent.hasSuffix($0) }
        }
    }

    private func number(_ sql: String, in url: URL) -> Int {
        var db: OpaquePointer?
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        sqlite3_open(url.path, &db)
        sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
    }

    private func execute(_ sql: String, in url: URL) {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        sqlite3_open(url.path, &db)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func damage(_ name: String, in url: URL) throws {
        let page = number("SELECT rootpage FROM sqlite_master WHERE name = '\(name)'", in: url)
        let size = number("PRAGMA page_size", in: url)
        XCTAssertGreaterThan(page, 1)
        let file = try FileHandle(forWritingTo: url)
        try file.seek(toOffset: UInt64((page - 1) * size))
        try file.write(contentsOf: Data(repeating: 0xFF, count: size))
        try file.close()
    }

    func testAtomicReplaceChunksBatchDownloadingFlushAndZeroNewMigrations() async throws {
        let store = try GRDBDownloadStore.inMemory()

        // Zero schema migration guarantee: latest migration must remain v2_downloads_option_resolution.
        let migrations = try await store.appliedMigrations()
        XCTAssertEqual(migrations, [
            "v1_downloads_and_bg_chunks",
            "v2_downloads_option_resolution"
        ])

        // Persist `.backgroundDownloading` task without any schema migration.
        let taskA = DownloadTaskRecord(
            id: "task-a",
            title: "B站 4K 长视频",
            platform: "B站",
            optionLabel: "4K",
            status: .backgroundDownloading
        )
        let taskB = DownloadTaskRecord(
            id: "task-b",
            title: "其他任务",
            platform: "YouTube",
            optionLabel: "1080P",
            status: .running
        )
        try await store.upsertTask(taskA)
        try await store.upsertTask(taskB)

        let fetchedA = try await store.fetchTask(id: "task-a")
        XCTAssertEqual(fetchedA?.status, .backgroundDownloading)

        // Seed stale/orphan chunks for task-a and an unrelated chunk for task-b.
        try await store.insertChunks([
            BackgroundChunkRecord(
                taskID: "task-a",
                streamIndex: 0,
                partFilePath: "/work/a/old.part",
                startOffset: 0,
                endOffset: 8_388_608,
                state: .downloading,
                sessionTaskIdentifier: 999
            ),
            BackgroundChunkRecord(
                taskID: "task-a",
                streamIndex: 0,
                partFilePath: "/work/a/old.part",
                startOffset: 8_388_608,
                endOffset: 16_777_216,
                state: .failed
            ),
            BackgroundChunkRecord(
                taskID: "task-b",
                streamIndex: 0,
                partFilePath: "/work/b/v.part",
                startOffset: 0,
                endOffset: 4096,
                state: .pending
            )
        ])
        let oldAChunks = try await store.fetchChunks(taskID: "task-a", states: nil)
        XCTAssertEqual(oldAChunks.count, 2)
        let maxOldID = oldAChunks.map(\.id).max() ?? 0

        // Atomically replace task-a chunks in a single transaction, backfilling AUTOINCREMENT IDs.
        let storeProtocol: any DownloadStore = store
        let replaced = try await storeProtocol.replaceChunks(taskID: "task-a", with: [
            BackgroundChunkRecord(
                taskID: "task-a",
                streamIndex: 0,
                partFilePath: "/work/a/v.part",
                startOffset: 0,
                endOffset: 67_108_864,
                state: .pending
            ),
            BackgroundChunkRecord(
                taskID: "task-a",
                streamIndex: 0,
                partFilePath: "/work/a/v.part",
                startOffset: 67_108_864,
                endOffset: 134_217_728,
                state: .pending
            ),
            BackgroundChunkRecord(
                taskID: "task-a",
                streamIndex: 1,
                partFilePath: "/work/a/a.part",
                startOffset: 0,
                endOffset: -1,
                state: .pending
            )
        ])
        XCTAssertEqual(replaced.count, 3)
        XCTAssertGreaterThan(replaced[0].id, maxOldID)
        XCTAssertGreaterThan(replaced[1].id, replaced[0].id)
        XCTAssertGreaterThan(replaced[2].id, replaced[1].id)
        XCTAssertTrue(replaced[2].isWholeFile)

        // Old orphan rows must be completely cleared while task-b remains intact.
        let currentA = try await storeProtocol.fetchChunks(taskID: "task-a", states: nil)
        XCTAssertEqual(currentA.map(\.id), replaced.map(\.id))
        let currentB = try await storeProtocol.fetchChunks(taskID: "task-b", states: nil)
        XCTAssertEqual(currentB.count, 1)

        // Batch mark first two chunks as downloading in a single transaction.
        try await storeProtocol.markChunksDownloading([
            (chunkID: replaced[0].id, sessionTaskIdentifier: 11),
            (chunkID: replaced[1].id, sessionTaskIdentifier: 12)
        ])
        let downloadingA = try await storeProtocol.fetchChunks(taskID: "task-a", states: [.downloading])
        XCTAssertEqual(downloadingA.count, 2)
        XCTAssertEqual(downloadingA.map(\.sessionTaskIdentifier), [11, 12])
        let stillPendingA = try await storeProtocol.fetchChunks(taskID: "task-a", states: [.pending])
        XCTAssertEqual(stillPendingA.map(\.id), [replaced[2].id])

        // Mark completed with temp file, then flush to `.part` (clears `local_file`, stays `.completed`).
        try await storeProtocol.markChunkCompleted(chunkID: replaced[0].id, localFilePath: "/work/a/bg/chunk_0.bin")
        let beforeFlush = try await storeProtocol.fetchChunks(taskID: "task-a", states: [.completed])
        XCTAssertEqual(beforeFlush.count, 1)
        XCTAssertEqual(beforeFlush[0].localFilePath, "/work/a/bg/chunk_0.bin")

        try await storeProtocol.markChunkFlushedToPart(chunkID: replaced[0].id)
        let afterFlush = try await storeProtocol.fetchChunks(taskID: "task-a", states: [.completed])
        XCTAssertEqual(afterFlush.count, 1)
        XCTAssertEqual(afterFlush[0].id, replaced[0].id)
        XCTAssertEqual(afterFlush[0].state, .completed)
        XCTAssertNil(afterFlush[0].localFilePath)

        // Verify `fetchTaskIDsWithChunks(states:)` through protocol existential.
        let completedTaskIDs = try await storeProtocol.fetchTaskIDsWithChunks(states: [.completed])
        XCTAssertEqual(completedTaskIDs, ["task-a"])
        let activeTaskIDs = try await storeProtocol.fetchTaskIDsWithChunks(states: [.pending, .downloading])
        XCTAssertEqual(Set(activeTaskIDs), Set(["task-a", "task-b"]))

        // Replacing with an empty array deletes all chunks for task-a without affecting task-b.
        let cleared = try await storeProtocol.replaceChunks(taskID: "task-a", with: [])
        XCTAssertTrue(cleared.isEmpty)
        let remainingA = try await storeProtocol.fetchChunks(taskID: "task-a", states: nil)
        XCTAssertTrue(remainingA.isEmpty)
        let remainingB = try await storeProtocol.fetchChunks(taskID: "task-b", states: nil)
        XCTAssertEqual(remainingB.count, 1)

        // Restart recovery maps `.backgroundDownloading` to `.paused`.
        let recovered = try await store.resetInterruptedTasksToPaused()
        let recoveredByID = Dictionary(uniqueKeysWithValues: recovered.map { ($0.id, $0) })
        XCTAssertEqual(recoveredByID["task-a"]?.status, .paused)
        XCTAssertEqual(recoveredByID["task-b"]?.status, .paused)
    }
}
