import Foundation

/// Where one of several links added together waits (`plan_batch` in bridge_parse.py).
public struct ParsePlace: Sendable, Equatable {
    /// The site whose line it waits in; empty when it can start at once.
    public var line: String
    public var many: Int
    public var site: String

    public init(line: String = "", many: Int = 0, site: String = "") {
        self.line = line
        self.many = many
        self.site = site
    }
}

/// Lines per site and pausing. The rules are in Python, in `app/pacing.py`.
public protocol ParseFlowService: Sendable {
    func planBatch(urls: [String]) async -> [ParsePlace]
    /// Seconds until this link may start; 0 = now. `busy`: how many of its line are being parsed.
    func parseTurn(url: String, place: ParsePlace, busy: Int) async -> Double
    /// The user asked for another try: no more waiting after an earlier check.
    func tryParsingNow(urls: [String], resuming: [String]) async
    func networkMoved() async
    /// Links that can be parsed even while their site asks for a check.
    func urlsAtHand(_ urls: [String]) async -> Set<String>
    /// `more`: other links of the same batch follow.
    func parseOutcome(
        url: String, probeCollection: Bool, cardID: String, more: Bool, onNote: @escaping @Sendable (String) -> Bool
    ) async throws -> ParseOutcome
}

extension PythonParseService: ParseFlowService {
    private func results(_ op: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let function = PythonBridgeFunction.results
        let json = try PythonBridgeJSON.encode(args.merging(["op": op]) { $1 })
        let raw = try await runtime.call(function: function, argsJSON: json)
        return try PythonBridgeJSON.unwrapAny(raw, function: function) as? [String: Any] ?? [:]
    }

    public func planBatch(urls: [String]) async -> [ParsePlace] {
        let rows = (try? await results("plan", ["urls": urls]))?["places"] as? [[Any]] ?? []
        return rows.map { row in
            guard row.count >= 3 else { return ParsePlace() }
            return ParsePlace(
                line: row[0] as? String ?? "", many: PythonBridgeJSON.intValue(row[1]) ?? 0, site: row[2] as? String ?? "")
        }
    }

    public func parseTurn(url: String, place: ParsePlace, busy: Int) async -> Double {
        let answer = try? await results("turn", ["url": url, "site": place.line, "many": place.many, "busy": busy])
        return PythonBridgeJSON.doubleValue(answer?["wait"]) ?? 0
    }

    public func tryParsingNow(urls: [String], resuming: [String]) async {
        _ = try? await results("try_now", ["urls": urls, "resuming": resuming])
    }

    public func networkMoved() async {
        _ = try? await results("moved")
    }

    public func urlsAtHand(_ urls: [String]) async -> Set<String> {
        Set((try? await results("at_hand", ["urls": urls]))?["urls"] as? [String] ?? [])
    }
}
