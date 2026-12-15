import XCTest
@testable import PanKit

final class PanContractTests: XCTestCase {
    func testPanProviderRawValuesMatchGoProtocol() {
        XCTAssertEqual(PanProvider.baidu.rawValue, "baidu")
        XCTAssertEqual(PanProvider.quark.rawValue, "quark")
        XCTAssertEqual(PanProvider.cloud123.rawValue, "pan123")
        XCTAssertEqual(PanProvider.mega.rawValue, "mega")
        XCTAssertEqual(PanProvider.pikpak.rawValue, "pikpak")
        XCTAssertEqual(PanProvider.torrent.rawValue, "torrent")
        XCTAssertEqual(PanProvider.telegram.rawValue, "telegram")
        XCTAssertEqual(PanTaskStatus.completed.rawValue, "completed")
    }

    func testFakePanEngineShareAccountsAndTelegramFlows() async throws {
        let engine = FakePanEngine()
        try await engine.start()
        let version = try await engine.ping()
        XCTAssertFalse(version.isEmpty)

        let links = await engine.detectAll(text: "https://pan.baidu.com/s/1abc")
        XCTAssertEqual(links.first?.provider, .baidu)

        let opened = try await engine.openShare(link: links[0], password: nil)
        XCTAssertFalse(opened.entries.isEmpty)

        let added = try await engine.addShareTasks(sessionID: opened.sessionID, entries: opened.entries, saveDir: "/tmp/pan")
        XCTAssertEqual(added.added.count, 1)

        let accounts = try await engine.accounts()
        XCTAssertTrue(accounts.contains { $0.provider == .baidu })

        let tgStatus = try await engine.tgSetAPI(apiID: 12345, apiHash: "0123456789abcdef0123456789abcdef")
        XCTAssertTrue(tgStatus.hasAPI)

        let tgOpen = try await engine.tgOpen(url: "https://t.me/example_channel")
        let scan = try await engine.tgScan(sessionID: tgOpen.sessionID, kind: .video, limit: 50)
        XCTAssertEqual(scan.items.count, 1)

        let tgAdded = try await engine.tgDownload(sessionID: tgOpen.sessionID, ids: [scan.items[0].id], saveDir: "/tmp/tg")
        XCTAssertEqual(tgAdded.added.count, 1)
    }

    func testFakePanBinaryTransportEmitsReadyLine() throws {
        final class LineCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ line: String) {
                lock.lock()
                items.append(line)
                lock.unlock()
            }
            var lines: [String] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }

        let transport = FakePanBinaryTransport()
        let collector = LineCollector()
        try transport.start(dataDir: "/data", downloadDir: "/dl", appVersion: "0.1.0", keyHex: "") { line in
            collector.append(line)
        }
        try transport.send(line: "{\"id\":1,\"method\":\"ping\"}")
        XCTAssertEqual(collector.lines.count, 1)
        XCTAssertTrue(collector.lines[0].contains("\"ready\""))
        XCTAssertEqual(transport.sentLines.count, 1)
        transport.stop()
    }
}
