import XCTest
@testable import LinkPlayer

final class ProtocolTests: XCTestCase {
    func testShortRequestArrivesBeforeWriterCloses() throws {
        let pipe = Pipe()
        let request = expectation(description: "focus while stdin remains open")
        let eof = expectation(description: "EOF")
        DispatchQueue.global().async {
            Input.listen(on: pipe.fileHandleForReading) { command in
                switch command {
                case .focus(1): request.fulfill()
                case .eof: eof.fulfill()
                default: XCTFail("unexpected command")
                }
                return true
            }
        }
        try pipe.fileHandleForWriting.write(contentsOf: Data(#"{"v":1,"type":"focus","id":1}"#.utf8) + Data([10]))
        wait(for: [request], timeout: 2)
        try pipe.fileHandleForWriting.close()
        wait(for: [eof], timeout: 2)
    }

    private func feed(_ chunks: [Data]) -> [Command] {
        var input = chunks.makeIterator()
        var commands = [Command]()
        Input.run(read: { input.next() }) {
            commands.append($0)
            return true
        }
        return commands
    }

    private func request(_ path: String, xml: String? = nil, burned: Bool = false, id: Int = 7) throws -> Data {
        var fields: [String: Any] = ["v": 1, "id": id, "type": "open", "videoPath": path, "burned": burned]
        fields["xmlPath"] = xml
        return try JSONSerialization.data(withJSONObject: fields)
    }

    private func fixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("clip.mp4")
        try Data([1, 2, 3]).write(to: url)
        return url
    }

    private func resolve(_ url: URL, id: Int, xml: String? = nil, burned: Bool = false) throws -> ResolvedMovie {
        let data = try request(url.path, xml: xml, burned: burned, id: id)
        guard case .open(let decodedID, let movie) = Command.decode(data) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        XCTAssertEqual(decodedID, id)
        return try ResolvedMovie(movie)
    }

    func testSameVideoWithNewXMLKeepsPlayback() throws {
        let url = try fixture()
        let xml = url.deletingLastPathComponent().appendingPathComponent("弹幕数据/clip.xml").path
        var current = try resolve(url, id: 1)
        XCTAssertTrue(current.updateIfSameVideo(try resolve(url, id: 2, xml: xml)))
        XCTAssertEqual(current.movie.xml?.path, xml)
    }

    func testSameVideoWithBurnedFlipKeepsPlayback() throws {
        let url = try fixture()
        var current = try resolve(url, id: 1)
        XCTAssertTrue(current.updateIfSameVideo(try resolve(url, id: 2, burned: true)))
        XCTAssertTrue(current.movie.burned)
        XCTAssertNil(current.movie.xml)
        XCTAssertTrue(current.updateIfSameVideo(try resolve(url, id: 3)))
        XCTAssertFalse(current.movie.burned)
    }

    func testDifferentVideoRequiresReplacement() throws {
        let original = try resolve(fixture(), id: 1)
        var current = original
        let other = try resolve(fixture(), id: 2)
        XCTAssertFalse(current.updateIfSameVideo(other))
        XCTAssertEqual(current, original)
    }

    func testHardLinkKeepsPlaybackAndUpdatesMetadata() throws {
        let url = try fixture()
        var current = try resolve(url, id: 1)
        let alias = url.deletingLastPathComponent().appendingPathComponent("alias.mp4")
        try FileManager.default.linkItem(at: url, to: alias)
        let linked = try resolve(alias, id: 2, burned: true)
        XCTAssertTrue(current.updateIfSameVideo(linked))
        XCTAssertEqual(current.movie.url, alias)
        XCTAssertTrue(current.movie.burned)
    }

    func testReplacementAtSamePathWithMatchingSizeAndDate() throws {
        let url = try fixture()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        var current = try resolve(url, id: 1)
        try Data([4, 5, 6]).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let replacement = try resolve(url, id: 2)
        XCTAssertNotEqual(current.identity.inode, replacement.identity.inode)
        XCTAssertFalse(current.updateIfSameVideo(replacement))
    }

    func testInPlaceSizeOrModificationChangeRequiresReplacement() throws {
        let url = try fixture()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        var current = try resolve(url, id: 1)
        try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(1)], ofItemAtPath: url.path)
        XCTAssertFalse(current.updateIfSameVideo(try resolve(url, id: 2)))
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: 1)
        try file.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let shorter = try resolve(url, id: 3)
        XCTAssertEqual(current.identity.inode, shorter.identity.inode)
        XCTAssertFalse(current.updateIfSameVideo(shorter))
    }

    func testSplitUTF8AndCoalescedLines() throws {
        let path = "/D/测 试.\"片\"\n(2).mp4"
        let xml = "/D/弹幕数据/测 试.\"片\"\n(2).xml"
        let data = try request(path, xml: xml) + Data("\n".utf8)
        let rest = Data("""
        {"v":1,"type":"focus","id":8}
        {"v":1,"type":"close","id":9}

        """.utf8)
        let movie = Movie(url: URL(filePath: path, directoryHint: .notDirectory),
                          xml: URL(filePath: xml, directoryHint: .notDirectory), burned: false)
        XCTAssertEqual(feed(data.map { Data([$0]) } + [rest]), [.open(7, movie), .focus(8), .close(9), .eof])
    }

    func testRejectInvalidFrames() {
        for frame in [
            "", "}", "[]",
            #"{"v":1,"id":-1,"type":"close"}"#, #"{"v":1,"id":0,"type":"close"}"#,
            #"{"v":1,"id":"private","type":"focus"}"#,
            #"{"v":1,"id":true,"type":"focus"}"#,
            #"{"v":1,"id":1,"type":"open","videoPath":"/a.mp4","burned":0}"#
        ] {
            XCTAssertEqual(Command.decode(Data(frame.utf8)), .invalid(0))
        }
        XCTAssertEqual(Command.decode(Data([255])), .invalid(0))
        XCTAssertEqual(Command.decode(Data(#"{"v":1,"id":1,"type":"open"}"#.utf8)), .invalid(1))
        XCTAssertEqual(Command.decode(Data(#"{"v":2,"id":2,"type":"close"}"#.utf8)), .invalid(2))
        XCTAssertEqual(Command.decode(Data(#"{"v":1,"id":3,"type":"seek"}"#.utf8)), .invalid(3))
    }

    func testLocalPathsAndBurnedMarker() throws {
        for path in ["", "a.mp4", "//host/file", "https://host/a", "file:///tmp/a", "/a\0b", "/dir/"] {
            XCTAssertEqual(Command.decode(try request(path)), .invalid(7))
        }
        for xml in ["/D/a.xml", "/D/弹幕数据/b.xml", "file:///D/弹幕数据/a.xml"] {
            XCTAssertEqual(Command.decode(try request("/D/a.mp4", xml: xml)), .invalid(7))
        }
        XCTAssertEqual(Command.decode(try request("/D/a.mp4", xml: "/D/弹幕数据/a.xml", burned: true)), .invalid(7))
        for (path, marked) in [("/[弹幕版]/a.mp4", false), ("/D/a[弹幕版] (2).mp4", true)] {
            guard case .open(_, let movie) = Command.decode(try request(path)) else { return XCTFail() }
            XCTAssertEqual(movie.burned, marked)
            XCTAssertNil(movie.xml)
        }
    }

    func testLimitAndRecovery() {
        let focus = Data(#"{"v":1,"id":2,"type":"focus"}"#.utf8)
        let padded = Data(repeating: 32, count: Input.limit - focus.count) + focus
        XCTAssertEqual(feed([padded, Data([10]), padded, focus, Data([10]), focus, Data([10])]),
                       [.focus(2), .invalid(0), .focus(2), .eof])
        XCTAssertEqual(feed([focus]), [.invalid(0), .eof])
        XCTAssertEqual(feed([]), [.eof])
    }

    func testReadErrorAndStop() {
        var commands = [Command]()
        Input.run(read: { throw CocoaError(.fileReadUnknown) }) {
            commands.append($0)
            return true
        }
        XCTAssertEqual(commands, [.eof])
        Input.run(read: { Data([10, 10]) }) {
            commands.append($0)
            return false
        }
        XCTAssertEqual(commands, [.eof, .invalid(0)])
    }

    func testEventsAreSingleLinesWithFixedFields() throws {
        for event in [
            Event(type: .ready, id: 0), Event(type: .opened, id: 2),
            Event(type: .state, id: 2, state: .ended), Event(type: .error, id: 2, code: .unplayable),
            Event(type: .requestQuit, id: 2), Event(type: .closed, id: 3)
        ] {
            let bytes = try event.line()
            XCTAssertEqual(bytes.last, 10)
            XCTAssertFalse(bytes.dropLast().contains(10))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(object["v"] as? Int, 1)
            XCTAssertEqual(object["id"] as? Int, event.id)
            XCTAssertEqual(object["type"] as? String, event.type.rawValue)
            XCTAssertEqual(object["state"] as? String, event.state?.rawValue)
            XCTAssertEqual(object["code"] as? String, event.code?.rawValue)
            XCTAssertTrue(Set(object.keys).isSubset(of: ["v", "id", "type", "code", "state"]))
        }
    }
}
