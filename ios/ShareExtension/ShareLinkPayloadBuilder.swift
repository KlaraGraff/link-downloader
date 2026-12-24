import Foundation

// MARK: - Link Extraction & Deep-Link Builder

enum ShareLinkPayloadBuilder {
    /// A test build has its own scheme, so that its share extension opens the test app (ios/Scripts/name_test_build.py).
    static let urlScheme = Bundle.main.object(forInfoDictionaryKey: "LDTestName") == nil ? "linkdl" : "linkdl-test"
    static let parseHost = "parse"
    static let maxPayloadLength = 2048

    private static let trailingTrimCharacters = CharacterSet(charactersIn: ".,;:!?)]}>'\"，。；！？、（）【】《》「」")

    /// Builds `linkdl://parse?url=<encoded>` matching `AppRouter.handleIncomingURL(_:)`.
    static func makeDeepLink(for rawPayload: String) -> URL? {
        let trimmed = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let bounded = trimmed.count > maxPayloadLength
            ? String(trimmed.prefix(maxPayloadLength))
            : trimmed
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = parseHost
        components.queryItems = [URLQueryItem(name: "url", value: bounded)]
        return components.url
    }

    /// Extracts a URL or link-bearing share snippet from arbitrary shared text.
    /// Recognises web URLs, `magnet:?`, `thunder://`, `tg://`, bare Bilibili `BV1...` IDs,
    /// `urn:btih:`/`urn:btmh:`, and bare 40-char hex infohashes.
    /// Preserves short pan-share snippets with extraction codes and short multi-link snippets
    /// so the host app's `HomeViewModel.classifyInput` can parse every link and password.
    static func extractPayload(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let directMatch = firstRegexMatch(
            in: trimmed,
            pattern: #"(?:magnet:\?[^\s"'<>，。；！？、（）【】《》「」]+|thunder://[^\s"'<>，。；！？、（）【】《》「」]+|tg://[^\s"'<>，。；！？、（）【】《》「」]+)"#,
            caseInsensitive: true
        ).map(trimTrailingPunctuation)

        let httpURLs = detectHTTPURLs(in: trimmed)

        // Preserve short multi-link text so the host app can split and dispatch every link.
        let totalDetectedLinks = httpURLs.count + (directMatch != nil ? 1 : 0)
        if totalDetectedLinks >= 2 && trimmed.count <= 512 {
            return trimmed
        }

        if let directMatch, !directMatch.isEmpty {
            return directMatch
        }

        if let detectedURL = httpURLs.first {
            // Keep short share text intact if it carries a cloud-drive extraction code.
            let lower = trimmed.lowercased()
            let carriesExtractionCode = lower.contains("提取码")
                || lower.contains("提取碼")
                || lower.contains("访问码")
                || lower.contains("訪問碼")
                || lower.contains("密码")
                || lower.contains("密碼")
                || lower.contains("pwd")
            if carriesExtractionCode && trimmed.count <= 512 {
                return trimmed
            }
            return detectedURL
        }

        // Bare Bilibili BV1 ID (case-sensitive 12-char BV1 + 9 alnum, matching app/core.py)
        if let bv = firstCaptureMatch(
            in: trimmed,
            pattern: #"(?<![A-Za-z0-9])(BV1[0-9A-Za-z]{9})(?![A-Za-z0-9])"#,
            caseInsensitive: false
        ) {
            return "https://www.bilibili.com/video/\(bv)"
        }

        // Bare urn:btih:... or urn:btmh:...
        if let urn = firstCaptureMatch(
            in: trimmed,
            pattern: #"(?<![=A-Za-z0-9&?])(?:xt=)?(urn:(?:btih:(?:[0-9A-Fa-f]{40}|[A-Za-z2-7]{32})|btmh:1220[0-9A-Fa-f]{64}))(?![0-9A-Za-z])"#,
            caseInsensitive: true
        ) {
            return "magnet:?xt=\(urn.lowercased())"
        }

        // Bare 40-char hex BitTorrent infohash
        if let infohash = firstCaptureMatch(
            in: trimmed,
            pattern: #"(?<![0-9A-Za-z])([0-9A-Fa-f]{40})(?![0-9A-Za-z])"#,
            caseInsensitive: false
        ) {
            return "magnet:?xt=urn:btih:\(infohash.lowercased())"
        }

        return nil
    }

    private static func detectHTTPURLs(in text: String) -> [String] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var results: [String] = []
        var seen: Set<String> = []
        for match in detector.matches(in: text, options: [], range: range) {
            guard let url = match.url else { continue }
            let scheme = url.scheme?.lowercased() ?? ""
            guard scheme == "http" || scheme == "https" else { continue }
            let abs = url.absoluteString
            if seen.insert(abs).inserted {
                results.append(abs)
            }
        }
        return results
    }

    private static func trimTrailingPunctuation(_ value: String) -> String {
        var result = value
        while let last = result.unicodeScalars.last, trailingTrimCharacters.contains(last) {
            result.removeLast()
        }
        return result
    }

    private static func firstRegexMatch(in text: String, pattern: String, caseInsensitive: Bool) -> String? {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    private static func firstCaptureMatch(in text: String, pattern: String, caseInsensitive: Bool) -> String? {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let swiftRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }
}
