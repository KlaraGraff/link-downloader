import Foundation
import XCTest
@testable import MediaKit

final class ClipReadAheadTests: XCTestCase {
    private static let kilobyte: Int64 = 1024
    private static let megabyte: Int64 = 1024 * 1024

    /// A file whose bytes follow from their position. Every request takes `delay`.
    private final class SlowSource: ClipByteSource, @unchecked Sendable {
        let totalBytes: Int64
        let contentTypeUTI = "public.mpeg-4"
        private let delay: Duration
        private let lock = NSLock()
        private var asked: [Range<Int64>] = []
        private var running = 0
        private var most = 0
        private var failures: Int
        private var down = false

        func setOffline(_ value: Bool) { lock.withLock { down = value } }
        var requests: [Range<Int64>] { lock.withLock { asked } }
        var mostAtOnce: Int { lock.withLock { most } }
        var fetched: Int64 { requests.reduce(0) { $0 + Int64($1.count) } }

        init(size: Int64, delay: Duration = .zero, failures: Int = 0) {
            totalBytes = size
            self.delay = delay
            self.failures = failures
        }

        static func bytes(_ range: Range<Int64>) -> Data {
            Data(range.map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 10) })
        }

        func readRange(start: Int64, end: Int64) async throws -> Data {
            let fails = lock.withLock {
                asked.append(start..<end)
                running += 1
                most = max(most, running)
                defer { failures = max(0, failures - 1) }
                return failures > 0 || down
            }
            defer { lock.withLock { running -= 1 } }
            try await Task.sleep(for: delay)
            if fails { throw MediaKitError.unreadableInput("offline") }
            return Self.bytes(start..<end)
        }

        func close() async {}
    }

    private func readAll(_ reader: ClipReadAhead, _ range: Range<Int64>, step: Int64 = .max) async throws -> Data {
        var all = Data()
        var at = range.lowerBound
        while at < range.upperBound {
            let data = try await reader.read(from: at, upTo: min(range.upperBound, step == .max ? .max : at + step))
            XCTAssertFalse(data.isEmpty)
            if data.isEmpty { break }
            all.append(data)
            at += Int64(data.count)
        }
        return all
    }

    func testLongReadUsesFewRequestsAndTwoAtOnce() async throws {
        let source = SlowSource(size: 20 * Self.megabyte, delay: .milliseconds(5))
        let range = 3 * Self.megabyte ..< 13 * Self.megabyte
        let data = try await readAll(ClipReadAhead(source: source), range)
        XCTAssertEqual(data, SlowSource.bytes(range))
        XCTAssertLessThanOrEqual(source.requests.count, 20)     // 40 with 256 KB each
        XCTAssertEqual(source.mostAtOnce, 2)
        XCTAssertLessThanOrEqual(source.fetched, 12 * Self.megabyte)
    }

    func testSmallReadsShareRequests() async throws {
        let source = SlowSource(size: 20 * Self.megabyte)
        let range = 5 * Self.megabyte + 7 ..< 7 * Self.megabyte
        let data = try await readAll(ClipReadAhead(source: source), range, step: 10 * Self.kilobyte)
        XCTAssertEqual(data, SlowSource.bytes(range))
        XCTAssertLessThanOrEqual(source.requests.count, 9)      // about 200 when each goes to the server
    }

    func testIndexAndMediaReadInTurnStillGrow() async throws {
        let source = SlowSource(size: 40 * Self.megabyte)
        let reader = ClipReadAhead(source: source)
        for i in Int64(0)..<160 {
            let index = i * 500 ..< i * 500 + 500
            let media = 20 * Self.megabyte + i * 50_000 ..< 20 * Self.megabyte + (i + 1) * 50_000
            let indexData = try await readAll(reader, index)
            let mediaData = try await readAll(reader, media)
            XCTAssertEqual(indexData, SlowSource.bytes(index))
            XCTAssertEqual(mediaData, SlowSource.bytes(media))
        }
        XCTAssertLessThanOrEqual(source.requests.count, 18)
    }

    func testShortReadsDoNotFetchMuchMore() async throws {
        for (used, extra) in [(1, 256 * Self.kilobyte), (200 * Self.kilobyte, 256 * Self.kilobyte),
                              (Self.megabyte, 256 * Self.kilobyte), (4 * Self.megabyte, 2 * Self.megabyte),
                              (20 * Self.megabyte, 2 * Self.megabyte)] {
            let source = SlowSource(size: 40 * Self.megabyte)
            _ = try await readAll(ClipReadAhead(source: source), 9 * Self.megabyte ..< 9 * Self.megabyte + used)
            XCTAssertLessThanOrEqual(source.fetched, used + extra, "used \(used)")
        }
    }

    func testReadsStopAtTheEndOfTheFile() async throws {
        let source = SlowSource(size: 1_000_001)
        let reader = ClipReadAhead(source: source)
        let data = try await readAll(reader, 0..<1_000_001)
        XCTAssertEqual(data, SlowSource.bytes(0..<1_000_001))
        XCTAssertTrue(source.requests.allSatisfy { $0.upperBound <= 1_000_001 })
        let after = try await reader.read(from: 1_000_001, upTo: 2_000_000)
        XCTAssertTrue(after.isEmpty)
    }

    func testFailedRequestIsAskedAgain() async throws {
        let source = SlowSource(size: 1000, failures: 1)
        let reader = ClipReadAhead(source: source)
        do {
            _ = try await reader.read(from: 0, upTo: 1000)
            XCTFail("The error must be reported")
        } catch MediaKitError.unreadableInput { }
        let data = try await reader.read(from: 0, upTo: 1000)
        XCTAssertEqual(data, SlowSource.bytes(0..<1000))
    }

    func testPieceFetchedAheadWhileOfflineIsAskedAgain() async throws {
        let source = SlowSource(size: 20 * Self.megabyte, delay: .milliseconds(5))
        let reader = ClipReadAhead(source: source)
        let first = try await readAll(reader, 0 ..< 3 * Self.megabyte)
        source.setOffline(true)
        let before = source.requests.count
        do {
            _ = try await readAll(reader, 3 * Self.megabyte ..< 8 * Self.megabyte)
            XCTFail("The error must be reported")
        } catch MediaKitError.unreadableInput { }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertGreaterThanOrEqual(source.requests.count, before + 2)  // the next piece failed too
        source.setOffline(false)
        let rest = try await readAll(reader, 3 * Self.megabyte ..< 8 * Self.megabyte)
        XCTAssertEqual(first + rest, SlowSource.bytes(0 ..< 8 * Self.megabyte))
    }

    func testCloseStopsRunningAndLaterReads() async throws {
        let source = SlowSource(size: 1000, delay: .seconds(60))
        let reader = ClipReadAhead(source: source)
        let running = Task { try await reader.read(from: 0, upTo: 1000) }
        while source.requests.isEmpty { await Task.yield() }
        await reader.close()
        do {
            _ = try await running.value
            XCTFail("The running read must stop")
        } catch is CancellationError { }
        do {
            _ = try await reader.read(from: 0, upTo: 1000)
            XCTFail("A closed reader must not ask again")
        } catch is CancellationError { }
        XCTAssertEqual(source.requests.count, 1)
    }
}
