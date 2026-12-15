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
        let sections = await services.library.sections()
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
}
