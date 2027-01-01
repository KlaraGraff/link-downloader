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

    @MainActor
    func testAlertWaitsForTheFirstLaunchSheetAndStaysUntilConfirmed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths.temporary(root: root)
        try FileManager.default.createDirectory(at: paths.applicationSupport, withIntermediateDirectories: true)
        try Data().write(to: paths.pythonHistoryNotice)
        let suite = "io.github.klaragraff.linkdownloader.test.launch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let env = AppEnvironment(core: makeCore(paths: paths), onboardingDefaults: defaults)

        env.presentOnboarding()
        env.showLaunchProblem(LaunchProblem(taskList: nil, historyLost: true))
        XCTAssertFalse(env.isLaunchProblemAlertPresented)
        env.isOnboardingPresented = false // the sheet still slides away
        XCTAssertFalse(env.isLaunchProblemAlertPresented)
        env.onboardingDidClose()
        XCTAssertTrue(env.isLaunchProblemAlertPresented)

        env.hideLaunchProblem() // closed by iOS, not by the user: it comes back at the next launch
        XCTAssertFalse(env.isLaunchProblemAlertPresented)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.pythonHistoryNotice.path))

        await env.confirmLaunchProblem()?.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pythonHistoryNotice.path))
    }

    private func makeCore(paths: StoragePaths) -> CoreServices {
        CoreServices(
            paths: paths, pythonRuntime: FakePythonRuntime(), parseService: FakeParseService(),
            downloadQueue: FakeDownloadQueue(), progressStore: FakeProgressStore(),
            backgroundTransfer: FakeBackgroundTransfer(), netGuard: FakeNetGuard(),
            library: FakeLibrary(), hostServices: FakeHostServices()
        )
    }
}
