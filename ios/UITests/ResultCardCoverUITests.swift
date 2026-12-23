import XCTest

/// A tap on a result card's cover plays the downloaded video, and only says so when there is none.
final class ResultCardCoverUITests: XCTestCase {
    private static let uiTimeout: TimeInterval = 10

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testCoverOpensDownloadedVideo() throws {
        let video = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "silent-subtitle", withExtension: "mp4"))
        try FileManager.default.copyItem(at: sample, to: video)
        defer { try? FileManager.default.removeItem(at: video) }

        let app = tapCover(launchArguments: ["-LD_UITEST_DOWNLOADED_VIDEO", video.path])
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["mediaPlayer.close"].waitForExistence(timeout: Self.uiTimeout), "The player should open")
    }

    func testCoverOfVideoNotDownloadedShowsMessage() {
        let app = tapCover(launchArguments: [])
        defer { app.terminate() }
        let message = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "还没下载")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: Self.uiTimeout))
        XCTAssertFalse(app.buttons["mediaPlayer.close"].exists)
    }

    private func tapCover(launchArguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-LD_UITEST_ISOLATED"] + launchArguments
        app.launch()
        let input = app.descendants(matching: .any)["home.linkInput"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: Self.uiTimeout))
        input.tap()
        input.typeText("https://example.com/video")
        app.buttons["解析链接"].tap()
        let cover = app.buttons["resultCard.cover"]
        XCTAssertTrue(cover.waitForExistence(timeout: Self.uiTimeout))
        cover.tap()
        return app
    }
}
