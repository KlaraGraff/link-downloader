import XCTest
@testable import PanKit

final class PanKitTests: XCTestCase {
    func testSystemResumePreservesManualPausesAndFailures() async throws {
        let engine = FakePanEngine(initialTasks: [PanTaskStatus.running, .failed, .queued, .running].enumerated().map {
            PanTask(id: String($0.offset), provider: .baidu, name: "job", status: $0.element, downloadedBytes: 0, totalBytes: 1)
        })
        try await engine.pause(taskID: "0")
        let paused = try await engine.pauseForSystem()
        XCTAssertEqual(paused, ["2", "3"])
        try await engine.pause(taskID: "3")
        try await engine.resumeSystemPaused()
        let tasks = try await engine.listTasks()
        XCTAssertEqual(tasks.map(\.status), [.paused, .failed, .running, .paused])
    }

    func testFakePanEngineDetectionAndPauseResume() async throws {
        let sampleTask = PanTask(
            id: "pan-1",
            provider: .quark,
            name: "sample.mkv",
            status: .running,
            downloadedBytes: 512,
            totalBytes: 2048
        )
        let engine = FakePanEngine(initialTasks: [sampleTask])
        try await engine.start()

        let detected = await engine.detect(text: "https://pan.quark.cn/s/abcdef123456")
        XCTAssertEqual(detected?.provider, .quark)

        let telegram = await engine.detect(text: "https://t.me/example_channel/42")
        XCTAssertEqual(telegram?.provider, .telegram)

        try await engine.pauseAll()
        let paused = try await engine.listTasks()
        XCTAssertEqual(paused.first?.status, .paused)

        try await engine.resumeAll()
        let resumed = try await engine.listTasks()
        XCTAssertEqual(resumed.first?.status, .running)

        await engine.stop()
    }
}
