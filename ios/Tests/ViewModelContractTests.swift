import CoreKit
import MediaKit
import PanKit
import XCTest
@testable import LinkDownloader

@MainActor
final class ViewModelContractTests: XCTestCase {
    /// Python writes the history record while it parses (bridge_parse.py), under the video's own key.
    func testHomeParseLeavesTheHistoryRecordToPython() async throws {
        let library = FakeLibrary()
        let vm = HomeViewModel(
            parseService: FakeParseService(), downloadQueue: FakeDownloadQueue(), panEngine: FakePanEngine(), library: library)
        await vm.submitVideoURLs(["https://example.com/video/1"])
        try await Task.sleep(for: .milliseconds(300))
        let records = await library.listParseRecords(query: "", kind: nil, sectionID: nil, limit: 10)
        XCTAssertFalse(vm.cards.isEmpty)
        XCTAssertTrue(records.isEmpty)
    }

    func testHomeViewModelClassifiesAndEnqueuesLinks() async throws {
        let queue = FakeDownloadQueue()
        let vm = HomeViewModel(parseService: FakeParseService(), downloadQueue: queue, panEngine: FakePanEngine())

        let panRoute = await vm.classifyInput("https://pan.quark.cn/s/abc123")
        if case .panLinks(let links) = panRoute {
            XCTAssertEqual(links.first?.provider, .quark)
        } else {
            XCTFail("Expected pan link route")
        }

        let tgRoute = await vm.classifyInput("https://t.me/demo_channel/10")
        if case .telegramLinks(let links) = tgRoute {
            XCTAssertEqual(links.count, 1)
        } else {
            XCTFail("Expected telegram link route")
        }

        await vm.submitVideoURLs(["https://www.bilibili.com/video/BV1GJ411x7h7"])
        XCTAssertEqual(vm.cards.count, 1)
        let cardID = vm.cards[0].id
        let enqueued = try await vm.enqueueCard(cardID: cardID)
        XCTAssertNotNil(enqueued)
        let queuedTasks = await queue.tasks()
        XCTAssertEqual(queuedTasks.count, 1)
    }

    func testTasksViewModelCombinesVideoAndPanAndAppliesDirtyProgress() async {
        let videoTask = DownloadTaskRecord(
            id: "v-1",
            title: "B站测试视频",
            platform: "B站",
            optionLabel: "1080P",
            status: .running
        )
        let panTask = PanTask(
            id: "p-1",
            provider: .baidu,
            name: "archive.zip",
            status: .running,
            downloadedBytes: 100,
            totalBytes: 1000
        )
        let progressStore = FakeProgressStore()
        let vm = TasksViewModel(
            downloadQueue: FakeDownloadQueue(initialTasks: [videoTask]),
            progressStore: progressStore,
            panEngine: FakePanEngine(initialTasks: [panTask]),
            netGuard: FakeNetGuard()
        )

        await vm.reload()
        XCTAssertEqual(vm.rows.count, 2)
        XCTAssertEqual(vm.activeCount, 2)

        await progressStore.update(
            TaskProgress(taskID: "video:v-1", fractionCompleted: 0.6, downloadedBytes: 600, totalBytes: 1000, speedBytesPerSecond: 2048, stageLabel: "下载中")
        )
        await vm.applyDirtyProgress()

        let updatedVideoRow = vm.rows.first { $0.rawTaskID == "v-1" }
        XCTAssertEqual(updatedVideoRow?.fractionCompleted ?? 0, 0.6, accuracy: 0.001)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 2048)
    }

    func testTasksViewModelHandlesUncertainPhotosSaveChoices() async throws {
        func failedTask(_ id: String) -> DownloadTaskRecord {
            DownloadTaskRecord(
                id: id, title: "相册测试", platform: "B站", optionLabel: "1080P", status: .failed,
                errorMessage: MediaSaverError.photoCommitUncertain.localizedDescription
            )
        }

        let retryQueue = FakeDownloadQueue(initialTasks: [failedTask("retry")])
        let retryVM = TasksViewModel(downloadQueue: retryQueue)
        await retryVM.reload()
        let retryRow = try XCTUnwrap(retryVM.uncertainPhotoCommitRow)
        await retryVM.resolvePhotosSave(row: retryRow, choice: .saveAgain)
        let retried = await retryQueue.tasks().first
        XCTAssertEqual(retried?.status, .queued)
        XCTAssertNil(retryVM.uncertainPhotoCommitRow)

        let acknowledgeQueue = FakeDownloadQueue(initialTasks: [failedTask("acknowledge")])
        let acknowledgeVM = TasksViewModel(downloadQueue: acknowledgeQueue)
        await acknowledgeVM.reload()
        let acknowledgeRow = try XCTUnwrap(acknowledgeVM.uncertainPhotoCommitRow)
        await acknowledgeVM.resolvePhotosSave(row: acknowledgeRow, choice: .alreadySaved)
        let completed = await acknowledgeQueue.tasks().first
        XCTAssertEqual(completed?.status, .done)
        XCTAssertEqual(completed?.savedWhere, "系统相册")
        XCTAssertNil(completed?.errorMessage)
    }

    func testLibraryPanTelegramLoginSettingsQRAndHelpViewModels() async throws {
        let core = CoreServices.populatedPreview
        let pan = FakePanEngine()
        try await pan.start()

        let libraryVM = LibraryViewModel(library: core.library, mediaSaver: core.mediaSaver, muxer: FakeMuxer())
        await libraryVM.reload()
        XCTAssertEqual(libraryVM.historyItems.count, 1)
        XCTAssertEqual(libraryVM.sections.count, 2)

        let panVM = PanViewModel(panEngine: pan, library: core.library)
        await panVM.refreshAccounts()
        XCTAssertFalse(panVM.accounts.isEmpty)
        await panVM.openShare(link: PanLink(provider: .quark, url: "https://pan.quark.cn/s/demo", id: "demo"))
        XCTAssertEqual(panVM.shares.count, 1)

        let tgVM = TelegramViewModel(panEngine: pan)
        try await tgVM.saveAPICredentials(apiID: 100, apiHash: "0123456789abcdef0123456789abcdef")
        XCTAssertTrue(tgVM.status.hasAPI)
        try await tgVM.openChannel(url: "https://t.me/demo")
        try await tgVM.scan(kind: .video)
        XCTAssertEqual(tgVM.visibleItems.count, 1)

        let loginVM = LoginViewModel(authService: core.authService)
        await loginVM.reload()
        try await loginVM.saveBiliWebCookies("SESSDATA=1")
        XCTAssertTrue(loginVM.biliAccount.loggedIn)

        let settingsVM = SettingsViewModel(
            pythonRuntime: core.pythonRuntime,
            coreUpdateService: core.coreUpdateService,
            netGuard: core.netGuard,
            preferencesStore: core.preferencesStore
        )
        await settingsVM.load()
        await settingsVM.runRuntimeSelfCheck()
        XCTAssertTrue(settingsVM.diagnostics?.isReady ?? false)

        let qrVM = QRScannerViewModel(parseService: core.parseService)
        let detected = await qrVM.handleDetectedPayload("分享链接 https://www.bilibili.com/video/BV1GJ411x7h7")
        XCTAssertEqual(detected, "https://www.bilibili.com/video/BV1GJ411x7h7")

        let helpVM = HelpViewModel(helpService: core.helpService)
        await helpVM.load()
        XCTAssertFalse(helpVM.guide.faq.isEmpty)
    }
}
