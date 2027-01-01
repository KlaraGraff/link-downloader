import CoreKit
import XCTest
@testable import LinkDownloader

final class LaunchProblemTests: XCTestCase {
    func testTextNamesOnlyWhatWasLost() throws {
        XCTAssertNil(LaunchProblem(taskList: nil, historyLost: false))

        let history = try XCTUnwrap(LaunchProblem(taskList: nil, historyLost: true))
        XCTAssertEqual(history.title, "历史记录有问题")
        XCTAssertFalse(history.message.contains("任务"))

        let tasks = try XCTUnwrap(LaunchProblem(taskList: .damagedFileKept, historyLost: false))
        XCTAssertEqual(tasks.title, "下载任务列表有问题")
        XCTAssertTrue(tasks.message.hasSuffix("已保存的视频和下载记录不受影响。"))

        for problem in [GRDBDownloadStore.OpenProblem.damagedFileKept, .unavailable] {
            let both = try XCTUnwrap(LaunchProblem(taskList: problem, historyLost: true))
            XCTAssertEqual(both.title, "下载任务列表和历史记录有问题")
            XCTAssertTrue(both.message.contains("历史记录已损坏"))
            XCTAssertFalse(both.message.contains("下载记录不受影响"))
        }
    }
}
