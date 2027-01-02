@testable import CoreKit
import XCTest
@testable import LinkDownloader

@MainActor
final class QualityBatchTests: XCTestCase {
    private func option(
        _ resolution: Int, size: Int64? = 1000, kind: MediaOptionKind = .video,
        original: Bool = false, premium: Bool = false, preview: Bool = false
    ) -> MediaOption {
        var option = MediaOption(id: 0, label: "\(resolution)p", container: "mp4", sizeBytes: size, kind: kind, resolution: resolution)
        option.original = original
        option.premium = premium
        option.preview = preview
        return option
    }

    private func card(_ options: [MediaOption], selected: Int = 0, gallery: String = "") -> HomeResultCard {
        let media = ParsedMedia(
            id: UUID().uuidString, key: "k", title: "t", platform: "p", sourceURL: "https://example.com", durationSeconds: 1,
            options: options, gallerySummary: gallery)
        return HomeResultCard(
            sourceURL: "https://example.com", batchNumber: 1,
            state: .video(media, selectedOptionIndex: selected, pickedImages: nil))
    }

    func testPicksTheHighestWithinTheLimitAndThePreferredVersion() {
        let options = [option(2160), option(1080, premium: true), option(1080), option(720), option(0, kind: .audio)]
        XCTAssertEqual(HomeFormatting.bestOptionIndex(in: options, maxResolution: 0), 0)
        XCTAssertEqual(HomeFormatting.bestOptionIndex(in: options, maxResolution: 1080), 1)
        XCTAssertEqual(HomeFormatting.bestOptionIndex(in: options, maxResolution: 1080, saveData: true), 2)
        // Saving data never goes to a lower resolution when only the original exists.
        XCTAssertEqual(HomeFormatting.bestOptionIndex(in: [option(1080, original: true), option(720)], maxResolution: 0, saveData: true), 0)
        // All above the limit: the last row of the lowest.
        XCTAssertEqual(HomeFormatting.bestOptionIndex(in: [option(1080), option(720), option(720)], maxResolution: 480), 2)
        // A preview is never chosen, and streams without a size keep the site's order.
        XCTAssertEqual(HomeFormatting.bestOptionIndex(in: [option(1080, preview: true), option(720)], maxResolution: 0), 1)
        XCTAssertEqual(HomeFormatting.bestOptionIndex(in: [option(0), option(0)], maxResolution: 0), 0)
        XCTAssertEqual(HomeFormatting.bestOptionIndex(in: [option(0), option(0)], maxResolution: 720), 1)
    }

    func testOnlyVideosTakePartAndTheSummaryCounts() {
        let cards = [
            card([option(2160, size: 4000), option(1080, size: 1500, premium: true)]),
            card([option(720, size: nil)]),
            card([option(1080), option(0, kind: .audio)], selected: 1),
            card([option(1080)], gallery: "3 张图片"),
            HomeResultCard(sourceURL: "u", batchNumber: 1, state: .parsing(waitingInQueue: false, note: ""))
        ]
        let batch = QualityBatch(cards: cards, cap: 1080, saveData: false)
        XCTAssertEqual(batch.picks.map(\.index), [1, 0])
        XCTAssertEqual(batch.summary, "2 个视频 · 将调整 1 个")
        XCTAssertEqual(batch.byteChange, -2500)
        XCTAssertEqual(batch.unknown, 1)
        XCTAssertEqual(batch.breakdown, ["1080p   高码率 1 个", "720p   普通 1 个"])
        XCTAssertEqual(QualityBatch(cards: cards, cap: 480, saveData: false).above, 2)
    }

    func testApplyRefusesAListThatChangedSinceThePreview() {
        let viewModel = HomeViewModel()
        viewModel.cards = [card([option(2160), option(1080)]), card([option(1080)])]
        XCTAssertTrue(viewModel.canSetBatchQuality)
        let batch = QualityBatch(cards: viewModel.cards, cap: 1080, saveData: false)
        viewModel.cards.append(card([option(720)]))
        XCTAssertFalse(viewModel.apply(batch))
        XCTAssertEqual(viewModel.cards[0].selectedOptionIndex, 0)
        XCTAssertTrue(viewModel.apply(QualityBatch(cards: viewModel.cards, cap: 1080, saveData: false)))
        XCTAssertEqual(viewModel.cards[0].selectedOptionIndex, 1)
    }

    func testAGifPostIsLeftAlone() {
        // As Python answers for a GIF post: small GIF, original GIF, MP4.
        let rows = ["image", "image", "video"].map { ["label": $0, "kind": $0, "res": 720] as [String: Any] }
        let options = PythonParseService.decodeMedia(["options": rows], fallbackURL: "https://example.com").options
        XCTAssertEqual(options.map(\.isVideo), [false, false, true])
        XCTAssertEqual(HomeFormatting.bestOptionIndex(in: options, maxResolution: 360), 0)
        XCTAssertFalse(card(options, selected: 2).canSetQuality)
    }
}
