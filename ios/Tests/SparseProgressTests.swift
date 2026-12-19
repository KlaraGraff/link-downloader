import CoreKit
import PanKit
import XCTest
@testable import LinkDownloader

@MainActor
final class SparseProgressTests: XCTestCase {
    private let store = LiveProgressStore()

    private func video(_ id: String, _ status: DownloadStatus = .running) -> DownloadTaskRecord {
        DownloadTaskRecord(id: id, title: id, platform: "Local", optionLabel: "720p", status: status)
    }

    private func pan(_ id: String, _ status: PanTaskStatus = .running) -> PanTask {
        PanTask(id: id, provider: .quark, name: id, status: status,
                downloadedBytes: 1, totalBytes: 100, speedBytesPerSecond: 7)
    }

    private func send(_ id: String, speed: Int64) {
        store.updateSync(TaskProgress(taskID: id, fractionCompleted: 0.4, downloadedBytes: 40,
                                      totalBytes: 100, speedBytesPerSecond: speed, stageLabel: "test"))
    }

    func testQualifiedKeysOverrideRawFallbackPerSource() async {
        let vm = TasksViewModel(progressStore: store)
        vm.handleQueueEvent(.snapshot([video("shared"), video("pan:shared")]))
        vm.handlePanEvent(.tasksUpdated(updated: [pan("shared")], removedIDs: []))
        let original = vm.rows
        send("shared", speed: 10)
        send("video:shared", speed: 20)
        send("missing", speed: 90)
        await vm.applyDirtyProgress()
        XCTAssertEqual(vm.rows.map(\.speedBytesPerSecond), [20, 0, 10])
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 30)

        send("pan:shared", speed: 40)
        send("shared", speed: 5)
        await vm.applyDirtyProgress()
        await vm.applyDirtyProgress()
        XCTAssertEqual(vm.rows.map(\.speedBytesPerSecond), [5, 40, 40])
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 85)
        XCTAssertEqual(vm.activeCount, 3)
        XCTAssertTrue(zip(original, vm.rows).allSatisfy { $0 === $1 })
    }

    func testPauseResumeCancelAndDeleteExcludeInactiveAndRemovedRows() async throws {
        let vm = TasksViewModel(downloadQueue: FakeDownloadQueue(initialTasks: [video("a")]),
                                progressStore: store, panEngine: FakePanEngine(initialTasks: [pan("a")]))
        await vm.reload()
        let row = try XCTUnwrap(vm.rows.first)
        send("video:a", speed: 18)
        await vm.applyDirtyProgress()
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 25)
        await vm.pause(row: row)
        XCTAssertEqual(vm.activeCount, 1)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 7)
        send("video:a", speed: 11)
        await vm.applyDirtyProgress()
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 7)
        await vm.resume(row: row)
        XCTAssertEqual(vm.activeCount, 2)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 7)
        send("a", speed: 4)
        await vm.applyDirtyProgress()
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 8)
        await vm.cancel(row: row)
        XCTAssertEqual(vm.activeCount, 1)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 4)
        await vm.remove(row: row)
        XCTAssertEqual(vm.rows.map(\.id), ["pan:a"])
        let remaining = try XCTUnwrap(vm.rows.first)
        await vm.cancel(row: remaining)
        send("a", speed: 99)
        await vm.applyDirtyProgress()
        XCTAssertTrue(vm.rows.isEmpty)
        XCTAssertEqual(vm.activeCount, 0)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 0)
        XCTAssertEqual(remaining.speedBytesPerSecond, 4)
    }

    func testEventsAndSnapshotReplacementMaintainTotalsAndOrder() async {
        let vm = TasksViewModel(progressStore: store)
        vm.handlePanEvent(.tasksUpdated(updated: [pan("p")], removedIDs: []))
        vm.handleQueueEvent(.taskUpdated(video("v")))
        send("v", speed: 30)
        await vm.applyDirtyProgress()
        XCTAssertEqual(vm.rows.map(\.id), ["video:v", "pan:p"])
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 37)
        vm.handleQueueEvent(.taskUpdated(video("v", .merging)))
        XCTAssertEqual(vm.activeCount, 2)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 7)
        send("v", speed: 22)
        await vm.applyDirtyProgress()
        vm.handleQueueEvent(.taskCompleted(video("v", .done), toastMessage: "done"))
        XCTAssertEqual(vm.lastToastMessage, "done")
        XCTAssertEqual(vm.activeCount, 1)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 7)
        vm.handleQueueEvent(.snapshot([video("other")]))
        vm.handlePanEvent(.tasksUpdated(updated: [pan("p", .completed)], removedIDs: []))
        send("v", speed: 99)
        send("other", speed: 12)
        await vm.applyDirtyProgress()
        XCTAssertEqual(vm.activeCount, 1)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 12)
        vm.handleQueueEvent(.taskRemoved("other"))
        vm.handleQueueEvent(.taskRemoved("other"))
        XCTAssertEqual(vm.activeCount, 0)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 0)
    }

    func testSnapshotExpandingAnExistingIDKeepsDistinctRows() async {
        let vm = TasksViewModel(progressStore: store)
        vm.handleQueueEvent(.snapshot([video("a")]))
        let first = vm.rows[0]
        vm.handleQueueEvent(.snapshot([video("a"), video("a")]))
        XCTAssertTrue(vm.rows[0] === first)
        XCTAssertFalse(vm.rows[1] === first)
        send("a", speed: 9)
        await vm.applyDirtyProgress()
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 18)
        vm.handleQueueEvent(.snapshot([video("a", .paused), video("a")]))
        XCTAssertEqual(vm.activeCount, 1)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 9)
    }

    func testDuplicateRowsReceiveProgressAndRemovalDropsBothContributions() async {
        let vm = TasksViewModel(progressStore: store)
        vm.rows = [TaskRowModel(panTask: pan("p")), TaskRowModel(panTask: pan("p"))]
        send("pan:p", speed: 9)
        await vm.applyDirtyProgress()
        XCTAssertEqual(vm.rows.map(\.speedBytesPerSecond), [9, 9])
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 18)
        vm.handlePanEvent(.tasksUpdated(updated: [pan("p", .paused)], removedIDs: ["p"]))
        XCTAssertEqual(vm.activeCount, 0)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 0)
    }
}
