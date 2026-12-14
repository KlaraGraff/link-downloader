import XCTest
@testable import PanKit

final class PanKitTests: XCTestCase {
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
