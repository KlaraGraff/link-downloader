import XCTest
@testable import PanKit

final class PanJSONWireTypesTests: XCTestCase {
    func testParseAllEightEngineEventsAndExitEvent() {
        // 1. ready
        let ready = PanWireParser.parseLine(#"{"event":"ready","data":{"version":"1.1.0","settings":{"downloadDir":"/dl","maxConcurrent":3,"connsPerTask":8,"speedLimitKB":512,"maxAutoRetries":5,"proxy":"127.0.0.1:7890"}}}"#)
        if case let .event(.ready(version, settings, retries)) = ready {
            XCTAssertEqual(version, "1.1.0")
            XCTAssertEqual(settings.downloadDirectory, "/dl")
            XCTAssertEqual(settings.maxConcurrentTasks, 3)
            XCTAssertEqual(settings.connectionsPerFile, 8)
            XCTAssertEqual(settings.speedLimitBytesPerSecond, 512 * 1024)
            XCTAssertEqual(settings.proxyURL, "127.0.0.1:7890")
            XCTAssertEqual(retries, 5)
        } else {
            XCTFail("Expected ready event, got \(String(describing: ready))")
        }

        // 2. tasks
        let tasks = PanWireParser.parseLine(#"{"event":"tasks","data":{"updated":[{"id":"t1","provider":"pan123","name":"demo.mkv","saveDir":"/dl","filePath":"/dl/demo.mkv","size":1000,"downloaded":250,"status":"running","phase":"下载中","error":"","needLogin":false,"speed":102400,"eta":7,"conns":4,"createdAt":100,"finishedAt":0,"retryAt":0,"verified":"MD5","files":0}],"removed":["t0"]}}"#)
        if case let .event(.tasksUpdated(updated, removed)) = tasks {
            XCTAssertEqual(updated.count, 1)
            XCTAssertEqual(updated[0].id, "t1")
            XCTAssertEqual(updated[0].provider, .cloud123)
            XCTAssertEqual(updated[0].status, .running)
            XCTAssertEqual(updated[0].downloadedBytes, 250)
            XCTAssertEqual(updated[0].totalBytes, 1000)
            XCTAssertEqual(updated[0].speedBytesPerSecond, 102400)
            XCTAssertEqual(updated[0].verified, "MD5")
            XCTAssertEqual(removed, ["t0"])
        } else {
            XCTFail("Expected tasks event")
        }

        // 3. progress
        let prog = PanWireParser.parseLine(#"{"event":"progress","data":{"totalSpeed":204800,"running":1,"items":[{"id":"t1","downloaded":500,"size":1000,"speed":204800,"eta":3,"phase":"下载中"}]}}"#)
        if case let .event(.progress(totalSpeed, items)) = prog {
            XCTAssertEqual(totalSpeed, 204800)
            XCTAssertEqual(items.count, 1)
            XCTAssertEqual(items[0].taskID, "t1")
            XCTAssertEqual(items[0].downloadedBytes, 500)
            XCTAssertEqual(items[0].etaSeconds, 3)
        } else {
            XCTFail("Expected progress event")
        }

        // 4. addProgress
        let addProg = PanWireParser.parseLine(#"{"event":"addProgress","data":{"sessionId":"s1","folders":4,"files":19}}"#)
        if case let .event(.addProgress(ap)) = addProg {
            XCTAssertEqual(ap, PanAddProgress(sessionID: "s1", folders: 4, files: 19))
        } else {
            XCTFail("Expected addProgress event")
        }

        // 5. listProgress (including firstPageEntries)
        let listProg = PanWireParser.parseLine(#"{"event":"listProgress","data":{"sessionId":"s1","dirId":"d1","loaded":50,"total":200,"entries":[{"id":"e1","name":"a.mp4","isDir":false,"size":4096,"path":"dir/a.mp4","modTime":1700000000}]}}"#)
        if case let .event(.listProgress(lp)) = listProg {
            XCTAssertEqual(lp.sessionID, "s1")
            XCTAssertEqual(lp.dirID, "d1")
            XCTAssertEqual(lp.loaded, 50)
            XCTAssertEqual(lp.total, 200)
            XCTAssertEqual(lp.firstPageEntries.count, 1)
            XCTAssertEqual(lp.firstPageEntries[0].name, "a.mp4")
            XCTAssertEqual(lp.firstPageEntries[0].relativePath, "dir/a.mp4")
        } else {
            XCTFail("Expected listProgress event")
        }

        // 6. tgScanProgress
        let tgScan = PanWireParser.parseLine(#"{"event":"tgScanProgress","data":{"sessionId":"tg1","kind":"video","loaded":12,"total":40}}"#)
        if case let .event(.tgScanProgress(sp)) = tgScan {
            XCTAssertEqual(sp, TelegramScanProgress(sessionID: "tg1", kind: "video", loaded: 12, total: 40))
        } else {
            XCTFail("Expected tgScanProgress event")
        }

        // 7. captcha
        let captcha = PanWireParser.parseLine(#"{"event":"captcha"}"#)
        if case .event(.captchaAsked) = captcha {
            // ok
        } else {
            XCTFail("Expected captchaAsked event")
        }

        // 8. fatal
        let fatal = PanWireParser.parseLine(#"{"event":"fatal","data":"无法创建数据目录"}"#)
        if case let .event(.fatal(msg)) = fatal {
            XCTAssertEqual(msg, "无法创建数据目录")
        } else {
            XCTFail("Expected fatal event")
        }

        // 9. synthetic exit
        let exitEvt = PanWireParser.parseLine(#"{"event":"exit","data":{"expected":false,"reason":"panic: boom"}}"#)
        if case let .event(.exited(expected, reason)) = exitEvt {
            XCTAssertFalse(expected)
            XCTAssertEqual(reason, "panic: boom")
        } else {
            XCTFail("Expected exited event")
        }
    }

    func testParseMalformedLinesReturnsNil() {
        XCTAssertNil(PanWireParser.parseLine(""))
        XCTAssertNil(PanWireParser.parseLine("   \n"))
        XCTAssertNil(PanWireParser.parseLine("{not valid json"))
        XCTAssertNil(PanWireParser.parseLine("[]"))
        XCTAssertNil(PanWireParser.parseLine(#"{"event":"unknownEvent","data":{}}"#))
    }

    func testWireTelegramDialogAcceptsNumericAndStringIDs() throws {
        let numericJSON = #"{"id":123456789,"url":"https://t.me/demo","kind":"channel","title":"Demo","username":"demo","avatar":"data:image/jpeg;base64,abc"}"#
        let d1 = try JSONDecoder().decode(WireTelegramDialog.self, from: Data(numericJSON.utf8)).toDomain()
        XCTAssertEqual(d1.id, "123456789")
        XCTAssertEqual(d1.title, "Demo")
        XCTAssertEqual(d1.avatarDataURI, "data:image/jpeg;base64,abc")

        let stringJSON = #"{"id":"saved","url":"tg://saved","kind":"saved","title":"收藏夹"}"#
        let d2 = try JSONDecoder().decode(WireTelegramDialog.self, from: Data(stringJSON.utf8)).toDomain()
        XCTAssertEqual(d2.id, "saved")
        XCTAssertEqual(d2.kind, "saved")
    }

    func testWireQRPollRejectedMapsToError() throws {
        let json = #"{"state":"rejected","message":"用户取消登录"}"#
        let poll = try JSONDecoder().decode(WireQRPollResult.self, from: Data(json.utf8)).toDomain()
        XCTAssertEqual(poll.status, .error)
        XCTAssertEqual(poll.message, "用户取消登录")
    }

    func testWireTreeResultFlattensDeterministically() throws {
        let json = #"{"dirs":{"d2":[{"id":"f2","name":"b.mp4","isDir":false,"size":20,"path":"d2/b.mp4","modTime":0}],"d1":[{"id":"f1","name":"a.mp4","isDir":false,"size":10,"path":"d1/a.mp4","modTime":0}]},"failed":0}"#
        let tree = try JSONDecoder().decode(WireTreeResult.self, from: Data(json.utf8))
        let entries = tree.flattenedEntries(preferredOrder: ["d1", "d2"])
        XCTAssertEqual(entries.map(\.id), ["f1", "f2"])
    }
}
