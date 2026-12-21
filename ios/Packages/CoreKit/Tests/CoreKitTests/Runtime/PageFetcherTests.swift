import Foundation
import Network
import WebKit
import XCTest
@testable import CoreKit

final class PageFetcherTests: XCTestCase {
    // MARK: - Pure Classification & Scoring Rules

    func testURLClassificationAndCandidateScoring() {
        let placeholderURLs = [
            "https://site.test/assets/javascript/empty2.mp4",
            "https://site.test/static/blank.mp4?v=1",
            "https://site.test/media/placeholder_01.mp4",
            "https://site.test/media/dummy.mp4",
            "https://site.test/ads/intro.mp4",
            "https://site.test/preroll/clip.mp4",
        ]
        for url in placeholderURLs {
            XCTAssertTrue(PageFetcher.isPlaceholderURL(url), "Expected placeholder: \(url)")
        }

        let realURLs = [
            "https://cdn.test/s111/chunklist.m3u8?vendtime=1",
            "https://cdn.test/s111/manifest.mpd?sig=abc",
            "https://cdn.test/movies/empty-house.mp4",
            "https://cdn.test/videos/blank_space_mv.mp4",
            "https://cdn.test/videos/movie.mp4",
        ]
        for url in realURLs {
            XCTAssertFalse(PageFetcher.isPlaceholderURL(url), "Unexpected placeholder: \(url)")
        }

        XCTAssertTrue(PageFetcher.isManifestURL("https://cdn.test/a/chunklist.m3u8?t=1"))
        XCTAssertTrue(PageFetcher.isManifestURL("https://cdn.test/a/stream.mpd"))
        XCTAssertFalse(PageFetcher.isManifestURL("https://cdn.test/a/movie.mp4"))

        let placeholder = MediaSniffCandidate(
            key: "a/empty2.mp4",
            url: "https://a.test/assets/javascript/empty2.mp4",
            referer: "https://a.test/play/1",
            order: 0,
            contentLength: 3_558
        )
        let tiny = MediaSniffCandidate(
            key: "a/tiny.mp4",
            url: "https://a.test/clips/tiny.mp4",
            referer: "https://a.test/play/1",
            order: 1,
            contentLength: 65_536
        )
        let unknown = MediaSniffCandidate(
            key: "a/unk.mp4",
            url: "https://a.test/clips/unk.mp4",
            referer: "https://a.test/play/1",
            order: 2,
            contentLength: nil
        )
        let large = MediaSniffCandidate(
            key: "a/movie.mp4",
            url: "https://a.test/media/movie.mp4",
            referer: "https://a.test/play/1",
            order: 3,
            contentLength: 5_000_000
        )
        let hls = MediaSniffCandidate(
            key: "b/chunklist.m3u8",
            url: "https://b.test/s111/chunklist.m3u8?sig=1",
            referer: "https://a.test/play/1",
            order: 4
        )

        XCTAssertFalse(placeholder.isStrong())
        XCTAssertFalse(tiny.isStrong())
        XCTAssertFalse(unknown.isStrong())
        XCTAssertTrue(large.isStrong())
        XCTAssertTrue(hls.isStrong())

        let ranked = MediaSniffCandidate.ranked([placeholder, tiny, unknown, large, hls])
        XCTAssertEqual(ranked.map(\.key), [
            "b/chunklist.m3u8",
            "a/movie.mp4",
            "a/unk.mp4",
            "a/tiny.mp4",
            "a/empty2.mp4",
        ])
    }

    // MARK: - Local HTTP Server + WKWebView Fixture Tests

    private static func isolatedFetcher() -> PageFetcher {
        PageFetcher(makeDataStore: { .nonPersistent() }, makeProbeConfiguration: { .ephemeral })
    }

    func testFetchUsesInjectedWebsiteDataStore() async throws {
        let server = try LocalFixtureHTTPServer()
        defer { server.stop() }
        let created = expectation(description: "Fetch requests an isolated store")
        let fetcher = PageFetcher(makeDataStore: {
            created.fulfill()
            return .nonPersistent()
        }, makeProbeConfiguration: { .ephemeral })
        let html = try await fetcher.fetch(url: "\(server.baseURL)/js-only-hls", marks: ["JSOnlyHLS"])
        XCTAssertTrue(html?.contains("JSOnlyHLS") == true)
        await fulfillment(of: [created], timeout: 1)
    }

    func testWatchPlaceholderThenDelayedHLSWins() async throws {
        let server = try LocalFixtureHTTPServer()
        defer { server.stop() }

        let fetcher = Self.isolatedFetcher()
        let pageURL = "\(server.baseURL)/placeholder-then-hls"
        let start = Date()
        let raw = try await fetcher.watch(
            url: pageURL,
            autoplayScript: "",
            timeoutSeconds: 12,
            quietSeconds: 1.5
        )
        let elapsed = Date().timeIntervalSince(start)
        let payload = try Self.parseJSON(raw)
        let hits = try XCTUnwrap(payload["hits"] as? [[String: Any]])

        XCTAssertFalse(hits.isEmpty, "Expected hits from WKWebView watch, got: \(raw)")
        let firstURL = try XCTUnwrap(hits.first?["url"] as? String)
        let firstReferer = try XCTUnwrap(hits.first?["referer"] as? String)
        XCTAssertTrue(firstURL.contains("/stream/chunklist.m3u8?token=abc"), "Expected m3u8 first, got: \(hits)")
        XCTAssertEqual(firstReferer, pageURL)
        XCTAssertLessThan(elapsed, 10.5, "Expected early exit once strong m3u8 arrived")
    }

    func testWatchJSOnlyHLS() async throws {
        let server = try LocalFixtureHTTPServer()
        defer { server.stop() }

        let fetcher = Self.isolatedFetcher()
        let pageURL = "\(server.baseURL)/js-only-hls"
        let raw = try await fetcher.watch(
            url: pageURL,
            autoplayScript: "",
            timeoutSeconds: 12,
            quietSeconds: 1.5
        )
        let payload = try Self.parseJSON(raw)
        let hits = try XCTUnwrap(payload["hits"] as? [[String: Any]])

        XCTAssertFalse(hits.isEmpty, "Expected JS-triggered m3u8 hit, got: \(raw)")
        let firstURL = try XCTUnwrap(hits.first?["url"] as? String)
        XCTAssertTrue(firstURL.contains("/stream/ep.m3u8?id=7"), "Unexpected first hit: \(hits)")
    }

    func testWatchLargeMP4OnlyEarlyExits() async throws {
        let server = try LocalFixtureHTTPServer()
        defer { server.stop() }

        let fetcher = Self.isolatedFetcher()
        let pageURL = "\(server.baseURL)/large-mp4"
        let start = Date()
        let raw = try await fetcher.watch(
            url: pageURL,
            autoplayScript: "",
            timeoutSeconds: 12,
            quietSeconds: 1.2
        )
        let elapsed = Date().timeIntervalSince(start)
        let payload = try Self.parseJSON(raw)
        let hits = try XCTUnwrap(payload["hits"] as? [[String: Any]])

        XCTAssertFalse(hits.isEmpty, "Expected large mp4 hit, got: \(raw)")
        let firstURL = try XCTUnwrap(hits.first?["url"] as? String)
        XCTAssertTrue(firstURL.contains("/media/movie.mp4"), "Unexpected first hit: \(hits)")
        XCTAssertLessThan(elapsed, 9.0, "Expected large mp4 (>= 1.5 MB) to trigger early exit")
    }

    func testWatchTimeoutReturnsBestCandidate() async throws {
        let server = try LocalFixtureHTTPServer()
        defer { server.stop() }

        let fetcher = Self.isolatedFetcher()
        let pageURL = "\(server.baseURL)/timeout-weak"
        let start = Date()
        let raw = try await fetcher.watch(
            url: pageURL,
            autoplayScript: "",
            timeoutSeconds: 4.5,
            quietSeconds: 1.0
        )
        let elapsed = Date().timeIntervalSince(start)
        let payload = try Self.parseJSON(raw)
        let hits = try XCTUnwrap(payload["hits"] as? [[String: Any]])

        XCTAssertGreaterThanOrEqual(elapsed, 4.0, "Weak/placeholder hits must not trigger early exit")
        XCTAssertGreaterThanOrEqual(hits.count, 2, "Expected both weak hits on timeout, got: \(hits)")
        let firstURL = try XCTUnwrap(hits.first?["url"] as? String)
        let lastURL = try XCTUnwrap(hits.last?["url"] as? String)
        XCTAssertTrue(firstURL.contains("/clips/preview.mp4"), "Expected non-placeholder clip first, got: \(hits)")
        XCTAssertTrue(lastURL.contains("/assets/javascript/empty2.mp4"), "Expected placeholder ranked last, got: \(hits)")
    }

    func testWatchCancellationStopsPromptly() async throws {
        let server = try LocalFixtureHTTPServer()
        defer { server.stop() }

        let fetcher = Self.isolatedFetcher()
        let pageURL = "\(server.baseURL)/timeout-weak"
        let start = Date()
        let task = Task {
            try await fetcher.watch(
                url: pageURL,
                autoplayScript: "",
                timeoutSeconds: 30,
                quietSeconds: 4
            )
        }
        try await Task.sleep(nanoseconds: 700_000_000)
        task.cancel()
        _ = try? await task.value
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 4.0, "Cancelling watch task must exit promptly")
    }

    // MARK: - Helpers

    private static func parseJSON(_ raw: String) throws -> [String: Any] {
        let data = try XCTUnwrap(raw.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private final class LocalFixtureHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "PageFetcherTests.LocalHTTP", attributes: .concurrent)
    private(set) var port: UInt16 = 0

    var baseURL: String { "http://127.0.0.1:\(port)" }

    init() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params, on: .any)

        let ready = DispatchSemaphore(value: 0)
        var listenError: Error?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.signal()
            case .failed(let err):
                listenError = err
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener.start(queue: queue)
        if ready.wait(timeout: .now() + 5) == .timedOut {
            listener.cancel()
            throw NSError(domain: "LocalFixtureHTTPServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Listener timeout"])
        }
        if let listenError {
            listener.cancel()
            throw listenError
        }
        guard let boundPort = listener.port?.rawValue else {
            listener.cancel()
            throw NSError(domain: "LocalFixtureHTTPServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "No bound port"])
        }
        self.port = boundPort
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveRequest(on: conn, buffer: Data())
    }

    private func receiveRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else {
                conn.cancel()
                return
            }
            var acc = buffer
            if let data {
                acc.append(data)
            }
            let sep = Data("\r\n\r\n".utf8)
            if acc.range(of: sep) != nil || isComplete || error != nil {
                let response = self.buildResponse(for: acc)
                conn.send(content: response, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            } else {
                self.receiveRequest(on: conn, buffer: acc)
            }
        }
    }

    private func buildResponse(for rawRequest: Data) -> Data {
        let reqText = String(data: rawRequest, encoding: .utf8) ?? ""
        let lines = reqText.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        let method = parts.first.map(String.init) ?? "GET"
        let fullPath = parts.count >= 2 ? String(parts[1]) : "/"
        let path = fullPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        let hasRange = lines.dropFirst().contains { $0.lowercased().hasPrefix("range:") }

        func http(
            status: String = "200 OK",
            contentType: String,
            body: Data = Data(),
            contentLength: Int? = nil,
            extraHeaders: [String] = []
        ) -> Data {
            let length = contentLength ?? body.count
            var headerLines = [
                "HTTP/1.1 \(status)",
                "Content-Type: \(contentType)",
                "Content-Length: \(length)",
                "Accept-Ranges: bytes",
                "Connection: close",
            ]
            headerLines.append(contentsOf: extraHeaders)
            var out = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            if method != "HEAD" {
                out.append(body)
            }
            return out
        }

        switch path {
        case "/placeholder-then-hls":
            let html = """
            <!doctype html><html><head><title>PlaceholderThenHLS</title></head><body>
            <video muted autoplay playsinline src="/assets/javascript/empty2.mp4"></video>
            <video muted autoplay playsinline src="/clips/tiny.mp4"></video>
            <script>
            setTimeout(() => { fetch("/stream/chunklist.m3u8?token=abc").catch(() => {}); }, 2000);
            </script></body></html>
            """
            return http(contentType: "text/html; charset=utf-8", body: Data(html.utf8))

        case "/js-only-hls":
            let html = """
            <!doctype html><html><head><title>JSOnlyHLS</title></head><body>
            <div id="root"></div><script>
            setTimeout(() => {
              const x = new XMLHttpRequest();
              x.open("GET", "/stream/ep.m3u8?id=7");
              x.send();
            }, 800);
            </script></body></html>
            """
            return http(contentType: "text/html; charset=utf-8", body: Data(html.utf8))

        case "/large-mp4":
            let html = """
            <!doctype html><html><head><title>LargeMP4</title></head><body>
            <video muted autoplay playsinline src="/media/movie.mp4"></video>
            </body></html>
            """
            return http(contentType: "text/html; charset=utf-8", body: Data(html.utf8))

        case "/timeout-weak":
            let html = """
            <!doctype html><html><head><title>WeakOnly</title></head><body>
            <video muted autoplay playsinline src="/assets/javascript/empty2.mp4"></video>
            <video muted autoplay playsinline src="/clips/preview.mp4"></video>
            </body></html>
            """
            return http(contentType: "text/html; charset=utf-8", body: Data(html.utf8))

        case "/stream/chunklist.m3u8", "/stream/ep.m3u8":
            let m3u8 = "#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:10.0,\nseg0.ts\n#EXT-X-ENDLIST\n"
            return http(contentType: "application/vnd.apple.mpegurl", body: Data(m3u8.utf8))

        case "/assets/javascript/empty2.mp4", "/clips/tiny.mp4":
            return http(contentType: "video/mp4", body: Data(count: 3_558))

        case "/clips/preview.mp4":
            return http(contentType: "video/mp4", body: Data(count: 65_536))

        case "/media/movie.mp4":
            let total = 2_500_000
            if method == "HEAD" {
                return http(contentType: "video/mp4", contentLength: total)
            }
            if hasRange {
                let slice = Data(count: 1_024)
                return http(
                    status: "206 Partial Content",
                    contentType: "video/mp4",
                    body: slice,
                    contentLength: slice.count,
                    extraHeaders: ["Content-Range: bytes 0-\(slice.count - 1)/\(total)"]
                )
            }
            return http(contentType: "video/mp4", body: Data(count: 4_096), contentLength: total)

        default:
            return http(status: "404 Not Found", contentType: "text/plain", body: Data("not found".utf8))
        }
    }
}
