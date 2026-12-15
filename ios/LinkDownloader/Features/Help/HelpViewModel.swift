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

    // Extended UI state for expandable entries and interactive onboarding tour sheet.
    var expandedEntryIDs: Set<String> = []
    var isTourSheetPresented: Bool = false
    var activeTourStepIndex: Int = 0

    init(helpService: any HelpService = FakeHelpService()) {
        self.helpService = helpService
    }

    var isSearching: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var filteredTour: [HelpGuideEntry] {
        guard isSearching else { return guide.tour }
        return guide.tour.filter { Self.matches($0, query: searchQuery) }
    }

    var filteredUsage: [HelpGuideEntry] {
        guard isSearching else { return guide.usage }
        return guide.usage.filter { Self.matches($0, query: searchQuery) }
    }

    var filteredFAQ: [HelpGuideEntry] {
        guard isSearching else { return guide.faq }
        return guide.faq.filter { Self.matches($0, query: searchQuery) }
    }

    var hasAnyVisibleContent: Bool {
        !filteredTour.isEmpty || !filteredUsage.isEmpty || !filteredFAQ.isEmpty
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

    func isExpanded(_ entry: HelpGuideEntry) -> Bool {
        isSearching || expandedEntryIDs.contains(entry.id)
    }

    func setExpanded(_ expanded: Bool, for entry: HelpGuideEntry) {
        if expanded {
            expandedEntryIDs.insert(entry.id)
        } else {
            expandedEntryIDs.remove(entry.id)
        }
    }

    func openTour(at index: Int = 0) {
        guard !guide.tour.isEmpty else { return }
        activeTourStepIndex = min(max(index, 0), guide.tour.count - 1)
        isTourSheetPresented = true
    }

    /// Multi-keyword search matching `HelpUi.kt`: every whitespace-separated token must appear in title or plain body.
    nonisolated static func matches(_ entry: HelpGuideEntry, query: String) -> Bool {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}"))
        let keywords = query
            .lowercased()
            .components(separatedBy: separators)
            .filter { !$0.isEmpty }
        guard !keywords.isEmpty else { return true }

        let normalizedBody = entry.body.replacingOccurrences(of: "**", with: "")
        let haystack = "\(entry.title)\n\(normalizedBody)".lowercased()
        return keywords.allSatisfy { haystack.contains($0) }
    }
}
