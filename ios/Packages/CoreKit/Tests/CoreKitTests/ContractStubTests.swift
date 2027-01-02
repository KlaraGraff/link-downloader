import XCTest
@testable import CoreKit

final class ContractStubTests: XCTestCase {
    func testDownloadStateMachineTransitionsAndNonCancellableFinishing() {
        XCTAssertTrue(DownloadStateMachine.canTransition(from: .queued, to: .running))
        XCTAssertTrue(DownloadStateMachine.canTransition(from: .running, to: .merging))
        XCTAssertTrue(DownloadStateMachine.canTransition(from: .merging, to: .saving))
        XCTAssertTrue(DownloadStateMachine.canTransition(from: .saving, to: .finishing))
        XCTAssertTrue(DownloadStateMachine.canTransition(from: .finishing, to: .done))

        // Finishing is past the point of no return: cannot cancel or pause.
        XCTAssertFalse(DownloadStatus.finishing.isCancellable)
        XCTAssertFalse(DownloadStateMachine.canTransition(from: .finishing, to: .cancelled))
        XCTAssertFalse(DownloadStateMachine.canTransition(from: .finishing, to: .paused))

        // Terminal states cannot jump back directly.
        XCTAssertFalse(DownloadStateMachine.canTransition(from: .done, to: .queued))
        XCTAssertFalse(DownloadStateMachine.canTransition(from: .cancelled, to: .running))

        // Restart recovery rules.
        XCTAssertEqual(DownloadStateMachine.statusAfterAppRestart(from: .running, hasSavedURI: false), .paused)
        XCTAssertEqual(DownloadStateMachine.statusAfterAppRestart(from: .merging, hasSavedURI: false), .paused)
        XCTAssertEqual(DownloadStateMachine.statusAfterAppRestart(from: .finishing, hasSavedURI: true), .done)
        XCTAssertEqual(DownloadStateMachine.statusAfterAppRestart(from: .finishing, hasSavedURI: false), .paused)
        XCTAssertEqual(DownloadStateMachine.statusAfterAppRestart(from: .done, hasSavedURI: true), .done)
    }

    func testStoragePathsLayoutMatchesSpecification() {
        let base = URL(fileURLWithPath: "/sandbox")
        let paths = StoragePaths(
            applicationSupport: base.appendingPathComponent("Library/Application Support", isDirectory: true),
            documents: base.appendingPathComponent("Documents", isDirectory: true),
            caches: base.appendingPathComponent("Library/Caches", isDirectory: true)
        )

        XCTAssertEqual(paths.pythonVideoDownloaderDir.lastPathComponent, "VideoDownloader")
        XCTAssertEqual(paths.pythonHistoryDB.lastPathComponent, "history.db")
        XCTAssertEqual(paths.pythonCookiesDir.lastPathComponent, "cookies")
        XCTAssertEqual(paths.panDataDir.lastPathComponent, "pan")
        XCTAssertEqual(paths.iosDatabaseURL.lastPathComponent, "ios.sqlite")
        XCTAssertEqual(paths.workDirectory(forTaskID: "t1").lastPathComponent, "t1")
        XCTAssertEqual(paths.backgroundChunksDirectory(forTaskID: "t1").lastPathComponent, "bg")
        XCTAssertEqual(paths.documentsCategoryDir(.pan).lastPathComponent, "网盘")
        XCTAssertEqual(paths.pythonTempDir.lastPathComponent, "tmp")
    }

    func testFakeDownloadStorePersistenceAndRestartRecovery() async throws {
        let running = DownloadTaskRecord(
            id: "task-running",
            title: "Video A",
            platform: "B站",
            optionLabel: "1080P",
            status: .running
        )
        let store = FakeDownloadStore(initialTasks: [running])

        try await store.insertChunks([
            BackgroundChunkRecord(
                taskID: running.id,
                streamIndex: 0,
                partFilePath: "/work/v.mp4.part",
                startOffset: 0,
                endOffset: 1024,
                state: .pending
            )
        ])
        let pending = try await store.fetchChunks(taskID: running.id, states: [.pending])
        XCTAssertEqual(pending.count, 1)

        try await store.markChunkCompleted(chunkID: pending[0].id, localFilePath: "/work/bg/c1.bin")
        let completed = try await store.fetchChunks(taskID: running.id, states: [.completed])
        XCTAssertEqual(completed.count, 1)

        let recovered = try await store.resetInterruptedTasksToPaused()
        XCTAssertEqual(recovered.first?.status, .paused)
    }

    func testFakeProgressStoreDirtyConsumption() async {
        let store = FakeProgressStore()
        await store.update(TaskProgress(taskID: "v1", fractionCompleted: 0.25, downloadedBytes: 250, totalBytes: 1000))
        let first = await store.consumeDirtySnapshot()
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first["v1"]?.downloadedBytes, 250)

        let second = await store.consumeDirtySnapshot()
        XCTAssertTrue(second.isEmpty)
    }

    func testFakeAuthLibraryCoreUpdateAndHelpStubs() async throws {
        let services = CoreServices.emptyPreview

        let bili = try await services.authService.saveBiliCookies(cookieHeader: "SESSDATA=abc; bili_jct=xyz")
        XCTAssertTrue(bili.loggedIn)
        let loggedOut = await services.authService.logoutBili()
        XCTAssertFalse(loggedOut.loggedIn)

        let sectionID = try await services.library.createSection(name: "测试分区", iconName: "folder", kind: .video)
        let sections = try await services.library.sections()
        XCTAssertTrue(sections.contains { $0.id == sectionID })

        let guide = try await services.helpService.loadHelpGuide()
        XCTAssertFalse(guide.tour.isEmpty)

        let info = await services.coreUpdateService.info()
        XCTAssertFalse(info.currentVersion.isEmpty)

        let transport = FakePyHostTransport()
        try transport.start(pythonHome: "/py", appSupport: "/sup", caches: "/cache")
        let raw = try transport.call(function: PythonBridgeFunction.diagnostics, argsJSON: "{}")
        XCTAssertTrue(raw.contains("\"ok\":true"))
    }

    func testBackgroundDownloadingStatusPropertiesAndStateMachineEdges() {
        let bg = DownloadStatus.backgroundDownloading
        XCTAssertEqual(bg.rawValue, "backgroundDownloading")
        XCTAssertTrue(bg.isActive)
        XCTAssertTrue(bg.isCancellable)
        XCTAssertFalse(bg.isPostProcessing)
        XCTAssertFalse(bg.isTerminal)
        XCTAssertFalse(bg.isResumable)
        XCTAssertFalse(bg.isRetryable)
        XCTAssertEqual(bg.localizedLabel, "后台下载中")

        // Exhaustive check of edges INTO `.backgroundDownloading`.
        let allowedSources: Set<DownloadStatus> = [.queued, .running, .backgroundDownloading]
        for source in DownloadStatus.allCases {
            XCTAssertEqual(
                DownloadStateMachine.canTransition(from: source, to: .backgroundDownloading),
                allowedSources.contains(source),
                "Unexpected transition \(source) -> .backgroundDownloading"
            )
        }

        // Exhaustive check of edges OUT OF `.backgroundDownloading`.
        let allowedTargets: Set<DownloadStatus> = [
            .backgroundDownloading,
            .queued,
            .paused,
            .merging,
            .converting,
            .burning,
            .saving,
            .failed,
            .cancelled
        ]
        for target in DownloadStatus.allCases {
            XCTAssertEqual(
                DownloadStateMachine.canTransition(from: .backgroundDownloading, to: target),
                allowedTargets.contains(target),
                "Unexpected transition .backgroundDownloading -> \(target)"
            )
        }

        // Restart recovery & work directory preservation.
        XCTAssertEqual(
            DownloadStateMachine.statusAfterAppRestart(from: .backgroundDownloading, hasSavedURI: false),
            .paused
        )
        XCTAssertEqual(
            DownloadStateMachine.statusAfterAppRestart(from: .backgroundDownloading, hasSavedURI: true),
            .paused
        )
        XCTAssertTrue(
            DownloadStateMachine.preservesWorkDirectory(on: .backgroundDownloading, failedDuringDownload: false)
        )
        XCTAssertTrue(
            DownloadStateMachine.preservesWorkDirectory(on: .backgroundDownloading, failedDuringDownload: true)
        )
    }

    func testBackgroundChunkIsWholeFileProperty() {
        let wholeRange = BackgroundChunkRange(streamIndex: 1, startOffset: 0, endOffset: -1)
        XCTAssertTrue(wholeRange.isWholeFile)
        XCTAssertEqual(wholeRange.length, 0)

        let zeroRange = BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: 0)
        XCTAssertFalse(zeroRange.isWholeFile)

        let normalRange = BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: 4096)
        XCTAssertFalse(normalRange.isWholeFile)
        XCTAssertEqual(normalRange.length, 4096)

        let wholeRecord = BackgroundChunkRecord(
            taskID: "t-whole",
            streamIndex: 1,
            partFilePath: "/work/a.m4a.part",
            startOffset: 0,
            endOffset: -1
        )
        XCTAssertTrue(wholeRecord.isWholeFile)

        let normalRecord = BackgroundChunkRecord(
            taskID: "t-normal",
            streamIndex: 0,
            partFilePath: "/work/v.mp4.part",
            startOffset: 0,
            endOffset: 8192
        )
        XCTAssertFalse(normalRecord.isWholeFile)
    }

    func testFakeDownloadStoreBatchReplaceFlushAndProtocolContracts() async throws {
        let store: any DownloadStore = FakeDownloadStore(initialTasks: [
            DownloadTaskRecord(id: "t1", title: "T1", platform: "B站", optionLabel: "1080P", status: .backgroundDownloading),
            DownloadTaskRecord(id: "t2", title: "T2", platform: "B站", optionLabel: "720P", status: .running)
        ])

        try await store.insertChunks([
            BackgroundChunkRecord(taskID: "t1", streamIndex: 0, partFilePath: "/work/old.part", startOffset: 0, endOffset: 512, state: .downloading),
            BackgroundChunkRecord(taskID: "t2", streamIndex: 0, partFilePath: "/work/t2.part", startOffset: 0, endOffset: 512, state: .pending)
        ])

        let replaced = try await store.replaceChunks(taskID: "t1", with: [
            BackgroundChunkRecord(taskID: "t1", streamIndex: 0, partFilePath: "/work/v.part", startOffset: 0, endOffset: 1024, state: .pending),
            BackgroundChunkRecord(taskID: "t1", streamIndex: 0, partFilePath: "/work/v.part", startOffset: 1024, endOffset: 2048, state: .pending)
        ])
        XCTAssertEqual(replaced.count, 2)
        XCTAssertGreaterThan(replaced[0].id, 0)
        XCTAssertGreaterThan(replaced[1].id, replaced[0].id)

        // Old orphan chunk for t1 is gone; t2 chunk is untouched.
        let t1All = try await store.fetchChunks(taskID: "t1", states: nil)
        XCTAssertEqual(t1All.map(\.id), replaced.map(\.id))
        let t2All = try await store.fetchChunks(taskID: "t2", states: nil)
        XCTAssertEqual(t2All.count, 1)

        try await store.markChunksDownloading([
            (chunkID: replaced[0].id, sessionTaskIdentifier: 101),
            (chunkID: replaced[1].id, sessionTaskIdentifier: 102)
        ])
        let downloading = try await store.fetchChunks(taskID: "t1", states: [.downloading])
        XCTAssertEqual(downloading.count, 2)
        XCTAssertEqual(downloading.map(\.sessionTaskIdentifier), [101, 102])

        try await store.markChunkCompleted(chunkID: replaced[0].id, localFilePath: "/work/bg/c0.bin")
        try await store.markChunkFlushedToPart(chunkID: replaced[0].id)
        let completed = try await store.fetchChunks(taskID: "t1", states: [.completed])
        XCTAssertEqual(completed.count, 1)
        XCTAssertNil(completed[0].localFilePath)

        let taskIDs = try await store.fetchTaskIDsWithChunks(states: [.completed, .pending])
        XCTAssertEqual(Set(taskIDs), Set(["t1", "t2"]))
        let emptyTaskIDs = try await store.fetchTaskIDsWithChunks(states: [])
        XCTAssertTrue(emptyTaskIDs.isEmpty)

        // Verify new BackgroundTransfer / DownloadQueue / NotificationDelivering protocol methods compile and work.
        let transfer: any BackgroundTransfer = FakeBackgroundTransfer()
        await transfer.handleAppDidEnterBackground(activeTaskIDs: ["t1"], isExpired: { false }) { _ in }
        let reclaimed = await transfer.cancelAndReclaim(taskID: "t1", flushCompleted: true)
        XCTAssertFalse(reclaimed)
        let reclaimedAll = await transfer.reclaimAllToForeground()
        XCTAssertTrue(reclaimedAll.isEmpty)
        let continuedActive = await transfer.isContinuedProcessingActive(for: "t1")
        XCTAssertFalse(continuedActive)

        let queue: any DownloadQueue = FakeDownloadQueue()
        await queue.reclaimFromBackground(taskIDs: ["t1"])

        let notifier: any NotificationDelivering = LocalNotifier(isEnabled: false)
        await notifier.notifyBackgroundReadyToMerge(taskID: "t1", title: "示例视频")
        await NoopNotifier().notifyBackgroundReadyToMerge(taskID: "t1", title: "示例视频")
    }
}
