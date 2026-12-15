import XCTest
@testable import CoreKit

final class LiveProgressStoreTests: XCTestCase {
    func testUnifiedKeySpaceAndDirtySnapshotConsumption() async {
        let store = LiveProgressStore()

        let videoKey = LiveProgressStore.videoKey(for: "v1")
        let panKey = LiveProgressStore.panKey(for: "p1")
        XCTAssertEqual(videoKey, "video:v1")
        XCTAssertEqual(panKey, "pan:p1")
        XCTAssertEqual(LiveProgressStore.videoKey(for: "video:v1"), "video:v1")

        await store.updateBatch([
            TaskProgress(taskID: videoKey, fractionCompleted: 0.25, downloadedBytes: 250, totalBytes: 1000, speedBytesPerSecond: 100, stageLabel: "下载中"),
            TaskProgress(taskID: panKey, fractionCompleted: 0.50, downloadedBytes: 500, totalBytes: 1000, speedBytesPerSecond: 200, stageLabel: "网盘下载")
        ])

        let firstDirty = await store.consumeDirtySnapshot()
        XCTAssertEqual(firstDirty.count, 2)
        XCTAssertEqual(firstDirty[videoKey]?.downloadedBytes, 250)
        XCTAssertEqual(firstDirty[panKey]?.downloadedBytes, 500)

        // Consuming again with no changes yields empty dictionary (4 Hz UI skips work).
        let secondDirty = await store.consumeDirtySnapshot()
        XCTAssertTrue(secondDirty.isEmpty)

        // Updating only video task marks only video task dirty.
        await store.update(TaskProgress(taskID: videoKey, fractionCompleted: 0.75, downloadedBytes: 750, totalBytes: 1000, speedBytesPerSecond: 300, stageLabel: "下载中"))
        let thirdDirty = await store.consumeDirtySnapshot()
        XCTAssertEqual(Array(thirdDirty.keys), [videoKey])
        XCTAssertEqual(thirdDirty[videoKey]?.downloadedBytes, 750)

        // Snapshot still holds both tasks.
        let full = await store.snapshot()
        XCTAssertEqual(full.count, 2)

        // Removing by raw ID cleans prefixed alias too.
        await store.remove(taskID: "v1")
        let afterRemove = await store.snapshot()
        XCTAssertNil(afterRemove[videoKey])
        XCTAssertNotNil(afterRemove[panKey])
    }

    func testConcurrentOffMainThreadUpdatesAreThreadSafe() async {
        let store = LiveProgressStore()

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    let key = LiveProgressStore.videoKey(for: "t-\(worker)")
                    for step in 1...100 {
                        store.updateSync(TaskProgress(
                            taskID: key,
                            fractionCompleted: Double(step) / 100.0,
                            downloadedBytes: Int64(step * 1024),
                            totalBytes: 100 * 1024,
                            speedBytesPerSecond: 4096,
                            stageLabel: "下载中"
                        ))
                    }
                }
            }
            group.addTask {
                for _ in 0..<25 {
                    _ = store.consumeDirtySnapshotSync()
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            }
        }

        let finalSnapshot = await store.snapshot()
        XCTAssertEqual(finalSnapshot.count, 8)
        for worker in 0..<8 {
            let key = LiveProgressStore.videoKey(for: "t-\(worker)")
            XCTAssertEqual(finalSnapshot[key]?.downloadedBytes, 100 * 1024)
        }
    }
}
