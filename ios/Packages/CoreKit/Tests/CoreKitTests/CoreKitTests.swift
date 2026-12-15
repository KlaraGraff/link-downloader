import XCTest
@testable import CoreKit

final class CoreKitTests: XCTestCase {
    func testFakeDownloadQueueAndProgressStoreLifecycle() async throws {
        let services = CoreServices.emptyPreview

        let urls = await services.parseService.extractURLs(from: "看看这个 https://www.bilibili.com/video/BV1GJ411x7h7 很不错")
        XCTAssertEqual(urls, ["https://www.bilibili.com/video/BV1GJ411x7h7"])

        let media = try await services.parseService.parse(url: urls[0])
        let task = try await services.downloadQueue.enqueue(media: media, optionIndex: 0, flags: DownloadFlags(subtitles: true))
        XCTAssertEqual(task.status, .queued)
        XCTAssertTrue(task.status.isActive)

        await services.downloadQueue.pause(taskID: task.id)
        let pausedTasks = await services.downloadQueue.tasks()
        XCTAssertEqual(pausedTasks.first?.status, .paused)
        XCTAssertFalse(pausedTasks.first?.status.isActive ?? true)

        await services.progressStore.update(
            TaskProgress(taskID: task.id, fractionCompleted: 0.42, downloadedBytes: 420, totalBytes: 1000, speedBytesPerSecond: 100, stageLabel: "下载中")
        )
        let snapshot = await services.progressStore.snapshot()
        XCTAssertEqual(snapshot[task.id]?.fractionCompleted ?? 0, 0.42, accuracy: 0.001)
    }
}
