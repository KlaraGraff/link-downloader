import CoreKit
import Foundation
import Observation

/// ViewModel contract for `QRScannerView` (owned and completed by WO-07).
@Observable
@MainActor
final class QRScannerViewModel {
    private let parseService: any ParseService

    var isCameraAvailable: Bool = false
    var lastDetectedPayload: String?
    var extractedLinks: [String] = []
    var isScanningPhoto: Bool = false
    var errorMessage: String?

    init(parseService: any ParseService = FakeParseService()) {
        self.parseService = parseService
    }

    func handleDetectedPayload(_ rawText: String) async -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lastDetectedPayload = trimmed
        let unwrapped = await parseService.unwrapLinks(in: trimmed)
        let urls = await parseService.extractURLs(from: unwrapped)
        extractedLinks = urls
        return urls.first ?? unwrapped
    }
}
