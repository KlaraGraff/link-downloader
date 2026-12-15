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
        let store = GRDBDownloadStore(lazyDatabaseURL: dbURL, fallbackToInMemoryOnFailure: false)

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
}
