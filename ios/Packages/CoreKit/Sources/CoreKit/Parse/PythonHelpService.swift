import Foundation

/// Concrete `HelpService` loading shared help/onboarding/FAQ content from `app/help_guide.py` via `help_json`.
public final class PythonHelpService: HelpService, @unchecked Sendable {
    private let runtime: any PythonRuntime

    public init(runtime: any PythonRuntime) {
        self.runtime = runtime
    }

    public func loadHelpGuide() async throws -> HelpGuideContent {
        let raw = try await runtime.call(function: PythonBridgeFunction.helpJSON, argsJSON: "{}")
        let dict = try PythonBridgeJSON.unwrapDictionary(raw, function: PythonBridgeFunction.helpJSON)

        let tour = Self.decodeEntries(dict["tour"])
        var usage = Self.decodeEntries(dict["usage"])
        var faq = Self.decodeEntries(dict["faq"])

        // `app/help_guide.py`'s `as_json('phone')` groups usage & FAQ into `groups: [[groupName, [[title, body], ...]]]`.
        if usage.isEmpty && faq.isEmpty, let groups = dict["groups"] as? [Any] {
            for item in groups {
                guard let pair = item as? [Any], pair.count >= 2 else { continue }
                let groupName = (pair[0] as? String) ?? ""
                let entries = Self.decodeEntries(pair[1])
                if groupName == "用法" {
                    usage.append(contentsOf: entries)
                } else {
                    faq.append(contentsOf: entries)
                }
            }
        }

        return HelpGuideContent(tour: tour, usage: usage, faq: faq)
    }

    private static func decodeEntries(_ raw: Any?) -> [HelpGuideEntry] {
        guard let list = raw as? [Any] else { return [] }
        var out: [HelpGuideEntry] = []
        out.reserveCapacity(list.count)
        for item in list {
            if let pair = item as? [Any], pair.count >= 2,
               let title = pair[0] as? String,
               let body = pair[1] as? String {
                out.append(HelpGuideEntry(title: title, body: body))
            } else if let obj = item as? [String: Any],
                      let title = (obj["title"] as? String) ?? (obj["t"] as? String),
                      let body = (obj["body"] as? String) ?? (obj["text"] as? String) {
                out.append(HelpGuideEntry(title: title, body: body))
            }
        }
        return out
    }
}
