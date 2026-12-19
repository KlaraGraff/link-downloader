import CoreKit
import PanKit
import XCTest
@testable import LinkDownloader

@MainActor
final class PanRowUpdateTests: XCTestCase {
    private func task(_ id: String, _ status: PanTaskStatus = .running) -> PanTask {
        PanTask(id: id, provider: .quark, name: id, status: status,
                downloadedBytes: 1, totalBytes: 10, speedBytesPerSecond: 7)
    }

    func testBurstKeepsSourceIdentityAndDisplayOrderAcrossReordering() async {
        let vm = TasksViewModel()
        let video = TaskRowModel(record: DownloadTaskRecord(
            id: "shared", title: "video", platform: "Local", optionLabel: "720p", status: .done
        ))
        let pan = TaskRowModel(panTask: task("shared"))
        let other = TaskRowModel(panTask: task("other"))
        vm.rows = [video, pan, other]

        vm.handlePanEvent(.tasksUpdated(updated: [task("other", .paused), task("shared", .paused)], removedIDs: []))
        XCTAssertEqual(vm.rows.map(\.id), ["video:shared", "pan:shared", "pan:other"])
        XCTAssertTrue(vm.rows[0] === video)
        XCTAssertEqual(video.title, "video")
        XCTAssertTrue(vm.rows[1] === pan && pan.isPaused)
        XCTAssertTrue(vm.rows[2] === other && other.isPaused)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 0)

        vm.rows.swapAt(1, 2)
        vm.handlePanEvent(.tasksUpdated(updated: [task("shared"), task("other")], removedIDs: []))
        XCTAssertTrue(vm.rows[1] === other && other.isActive)
        XCTAssertTrue(vm.rows[2] === pan && pan.isActive)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 14)

        vm.handlePanEvent(.tasksUpdated(updated: [], removedIDs: ["shared", "unknown"]))
        XCTAssertEqual(vm.rows.map(\.id), ["video:shared", "pan:other"])
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 7)
    }

    func testDuplicateSnapshotIDsStillUpdateOnlyTheFirstMatch() async {
        let vm = TasksViewModel()
        let first = TaskRowModel(panTask: task("same"))
        let second = TaskRowModel(panTask: task("same"))
        vm.rows = [first, second]

        vm.handlePanEvent(.tasksUpdated(updated: [task("same", .paused), task("new")], removedIDs: []))
        XCTAssertTrue(first.isPaused)
        XCTAssertTrue(second.isActive)
        XCTAssertEqual(vm.rows.map(\.id), ["pan:same", "pan:same", "pan:new"])
    }

    func testRemovalsPrecedeUpsertsAndRepeatedNewIDsKeepTheirFirstPosition() async {
        let vm = TasksViewModel()
        let removed = TaskRowModel(panTask: task("old"))
        let kept = TaskRowModel(panTask: task("kept"))
        vm.rows = [removed, kept]

        vm.handlePanEvent(.tasksUpdated(
            updated: [task("new"), task("old", .paused), task("kept", .paused), task("new", .failed)],
            removedIDs: ["old", "missing"]
        ))
        XCTAssertEqual(vm.rows.map(\.id), ["pan:kept", "pan:new", "pan:old"])
        XCTAssertTrue(vm.rows[0] === kept && kept.isPaused)
        XCTAssertTrue(vm.rows[1].isFailed)
        XCTAssertFalse(vm.rows[2] === removed)
        XCTAssertTrue(vm.rows[2].isPaused)
        let inserted = vm.rows[1]

        vm.handlePanEvent(.tasksUpdated(updated: [task("new")], removedIDs: ["kept"]))
        XCTAssertEqual(vm.rows.map(\.id), ["pan:new", "pan:old"])
        XCTAssertTrue(vm.rows[0] === inserted && inserted.isActive)
        XCTAssertEqual(vm.totalSpeedBytesPerSecond, 7)
    }
}
