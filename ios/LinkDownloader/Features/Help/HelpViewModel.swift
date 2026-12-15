import CoreKit
import Foundation
import Observation

/// ViewModel contract for `HelpView` (owned and completed by WO-07).
@Observable
@MainActor
final class HelpViewModel {
    private let helpService: any HelpService

    var guide: HelpGuideContent = HelpGuideContent()
    var searchQuery: String = ""
    var isLoading: Bool = false
    var errorMessage: String?

    init(helpService: any HelpService = FakeHelpService()) {
        self.helpService = helpService
    }

    var filteredFAQ: [HelpGuideEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return guide.faq }
        return guide.faq.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.body.localizedCaseInsensitiveContains(q)
        }
    }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            guide = try await helpService.loadHelpGuide()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
