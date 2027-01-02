import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MediaKit

final class PictureCompactorTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("compact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func write(_ name: String, type: UTType = .jpeg, width: Int = 40, height: Int = 20, alpha: CGFloat = 1,
                       space: CFString = CGColorSpace.sRGB, frames: Int = 1, orientation: Int = 1) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: XCTUnwrap(CGColorSpace(name: space)),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: alpha)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, frames, nil))
        for _ in 0..<frames {
            CGImageDestinationAddImage(output, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return url
    }

    private func compact(_ source: URL) throws -> (type: String?, width: Int, height: Int)? {
        let target = folder.appendingPathComponent("out-\(UUID().uuidString)")
        guard PictureCompactor.encode(source, to: target) else { return nil }
        let input = try XCTUnwrap(CGImageSourceCreateWithURL(target as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(input, 0, nil))
        return (CGImageSourceGetType(input) as String?, image.width, image.height)
    }

    func testLargePictureBecomesASmallerJPEGAndTurnsUpright() throws {
        let source = try write("a.jpg", width: 3200, height: 1600, orientation: 6)
        let before = try Data(contentsOf: source)
        let result = try XCTUnwrap(try compact(source))
        XCTAssertEqual(result.type, UTType.jpeg.identifier)
        XCTAssertEqual([result.width, result.height], [800, 1600])
        XCTAssertEqual(try Data(contentsOf: source), before)
    }

    func testSmallPictureIsNotEnlarged() throws {
        let result = try XCTUnwrap(try compact(try write("a.heic", type: .heic, width: 64, height: 32)))
        XCTAssertEqual([result.width, result.height], [64, 32])
    }

    func testAlphaChannelCountsOnlyWhenItIsUsed() throws {
        XCTAssertNotNil(try compact(try write("solid.png", type: .png)))
        XCTAssertNil(try compact(try write("clear.png", type: .png, alpha: 0.5)))
    }

    func testPicturesThatWouldLoseSomethingAreLeftAlone() throws {
        XCTAssertNil(try compact(try write("p3.jpg", space: CGColorSpace.displayP3)))
        XCTAssertNil(try compact(try write("a.gif", type: .gif, frames: 2)))
        XCTAssertNil(try compact(try write("one.gif", type: .gif)))
        let text = folder.appendingPathComponent("page.jpg")
        try Data("<html>not a picture</html>".utf8).write(to: text)
        XCTAssertNil(try compact(text))
    }

    func testPictureWithAnAttachedClipIsLeftAlone() throws {
        let clip = Data([0, 0, 0, 16]) + Data("mpvd".utf8) + Data(repeating: 0, count: 8)
        for source in [try write("live.jpg"), try write("live.heic", type: .heic)] {
            XCTAssertTrue(PictureCompactor.isPlainFile(source))
            try (Data(contentsOf: source) + clip).write(to: source)
            XCTAssertFalse(PictureCompactor.isPlainFile(source), source.lastPathComponent)
            XCTAssertNil(try compact(source))
        }
    }
}
