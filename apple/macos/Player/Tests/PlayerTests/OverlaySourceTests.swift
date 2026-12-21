import MediaKit
import XCTest
@testable import LinkPlayer

final class OverlaySourceTests: XCTestCase {
    private func xml(_ body: String) -> Data { Data("<i>\(body)</i>".utf8) }
    private let entry = #"<d p="0,1,25,16777215">A</d>"#

    func testDamageAndEntities() {
        XCTAssertTrue(OverlaySource.valid(xml(entry)))
        for data in [Data(), xml(""), xml(entry + "<d>"), Data([0xff]), xml(entry + "\0"),
                     Data("<!DOCTYPE i [<!ENTITY x SYSTEM 'file:///dev/null'>]><i>\(entry)</i>".utf8),
                     xml(#"<d p="0,1,25,1"><d p="0,1,25,1">nested</d></d>"#)] {
            XCTAssertFalse(OverlaySource.valid(data))
        }
    }

    func testLimits() {
        XCTAssertFalse(OverlaySource.valid(Data(repeating: 32, count: OverlaySource.byteLimit + 1)))
        XCTAssertFalse(OverlaySource.valid(xml(String(repeating: entry, count: OverlaySource.entryLimit + 1))))
        let full = String(repeating: "a", count: 256)
        XCTAssertTrue(OverlaySource.valid(xml(#"<d p="1,1,64,0">\#(full)</d>"#)))
        XCTAssertFalse(OverlaySource.valid(xml(#"<d p="1,1,64,0">\#(full)&amp;</d>"#)))
        for font in ["-1", "0", "65", "1e99", "NaN", String(Int.max), String(Int.min)] {
            XCTAssertFalse(OverlaySource.valid(xml(#"<d p="1,1,\#(font),0">x</d>"#)))
        }
        for time in ["nan", "inf", "1e300", "-1"] {
            XCTAssertFalse(OverlaySource.valid(xml(#"<d p="\#(time),1,25,0">x</d>"#)))
        }
    }

    func testBurnedAndWrongPathNeverRead() async {
        for (stem, burned, name) in [("A", true, "A"), ("A[弹幕版]", false, "A[弹幕版]"),
                                    ("A", false, "B")] {
            let movie = Movie(url: URL(filePath: "/tmp/\(stem).mp4", directoryHint: .notDirectory),
                              xml: URL(filePath: "/tmp/弹幕数据/\(name).xml", directoryHint: .notDirectory),
                              burned: burned)
            let data = await OverlaySource().load(movie) { _ in
                XCTFail("Unexpected XML read")
                return Data()
            }
            XCTAssertNil(data)
        }
    }

    func testFileAndDirectoryLinksAndOversize() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let folder = root.appending(path: "弹幕数据", directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = folder.appending(path: "A.v2.xml", directoryHint: .notDirectory)
        let movie = Movie(url: root.appending(path: "A.v2.mp4", directoryHint: .notDirectory),
                          xml: file, burned: false)
        let source = OverlaySource()
        try xml(entry).write(to: file)
        let good = await source.load(movie)
        XCTAssertEqual(good, xml(entry))
        let other = root.appending(path: "other")
        try fm.moveItem(at: file, to: other)
        try fm.createSymbolicLink(at: file, withDestinationURL: other)
        let link = await source.load(movie)
        XCTAssertNil(link)
        try fm.removeItem(at: file)
        try Data(repeating: 32, count: OverlaySource.byteLimit + 1).write(to: file)
        let huge = await source.load(movie)
        XCTAssertNil(huge)
        try xml(entry).write(to: file)
        let moved = root.appending(path: "moved", directoryHint: .isDirectory)
        try fm.moveItem(at: folder, to: moved)
        try fm.createSymbolicLink(at: folder, withDestinationURL: moved)
        let redirected = await source.load(movie)
        XCTAssertNil(redirected)
    }

    func testOutOfOrderCompletions() {
        var revision = OverlayRevision()
        let old = revision.advance()
        let current = revision.advance()
        XCTAssertEqual([current, old].filter(revision.accepts), [current])
        _ = revision.advance()
        XCTAssertFalse(revision.accepts(current))
    }

    func testBoundariesAndFilteredSource() async throws {
        var options = DanmakuOptions()
        options.stride = 1
        let source = OverlaySource()
        let size = CGSize(width: 1920, height: 1080)
        let data = xml(entry + #"<d p="1,5,25,1">top</d>"#)
        let timeline = await source.timeline(data, pixels: size, options: options)
        let layout = try XCTUnwrap(timeline?.layout)
        XCTAssertEqual(layout.visibleIndices(at: 0), [0])
        XCTAssertEqual(layout.visibleIndices(at: 1), [0, 1])
        XCTAssertEqual(layout.visibleIndices(at: 5), [0])
        XCTAssertTrue(layout.visibleIndices(at: 8).isEmpty)
        XCTAssertEqual(layout.visibleIndices(at: 0, ahead: 1), [0, 1])
        options.blockLevel = 10
        let filtered = await source.timeline(data, pixels: size, options: options)
        XCTAssertEqual(filtered?.layout.items.count, 0)
        XCTAssertEqual(filtered?.layout.hasSourceItems, true)
    }

    func testPausedResizeReusesRasterButScalesBottomSprite() async throws {
        let pixels = CGSize(width: 1920, height: 1080)
        let data = xml(#"<d p="0,4,25,1">bottom</d>"#)
        let result = await OverlaySource().timeline(data, pixels: pixels, options: DanmakuOptions())
        let timeline = try XCTUnwrap(result)
        let sprites = await timeline.sprites(at: 1)
        let sprite = try XCTUnwrap(sprites[0])
        let origin = sprite.origin(at: 1, item: timeline.layout.items[0], layout: timeline.layout)
        var scale = OverlayScale()
        XCTAssertTrue(scale.update(width: 1600, pixelWidth: pixels.width))
        let before = scale.size(for: sprite.image)
        let bottom = origin.y * scale.pointsPerPixel + before.height
        XCTAssertTrue(scale.update(width: 1280, pixelWidth: pixels.width))
        let after = scale.size(for: sprite.image)
        XCTAssertEqual(after.width, before.width * 0.8, accuracy: 0.001)
        XCTAssertEqual(after.height, before.height * 0.8, accuracy: 0.001)
        XCTAssertEqual(origin.y * scale.pointsPerPixel + after.height, bottom * 0.8, accuracy: 0.001)
        XCTAssertFalse(scale.update(width: 1280, pixelWidth: pixels.width))
    }

    func testDenseWindowBudget() async {
        let text = String(repeating: "W", count: 220)
        let data = xml(String(repeating: #"<d p="0,5,64,1">\#(text)</d>"#, count: 50))
        XCTAssertTrue(OverlaySource.valid(data))
        let timeline = await OverlaySource().timeline(data, pixels: CGSize(width: 1920, height: 1080),
                                                      options: DanmakuOptions())
        XCTAssertNil(timeline)
    }
}
