import CoreKit
import Foundation
import MediaKit
import Observation

enum LibraryDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case downloads = "下载记录"
    case parses = "解析记录"

    var id: String { rawValue }
}

/// ViewModel contract for `LibraryView` (owned and completed by WO-06).
@Observable
@MainActor
final class LibraryViewModel {
    private let library: any Library
    private let mediaSaver: any MediaSaver
    private let muxer: any Muxer

    var mode: LibraryDisplayMode = .downloads
    var selectedSectionID: Int64?
    var searchQuery: String = ""
    var historyItems: [HistoryItem] = []
    var parseRecords: [ParseRecord] = []
    var sections: [LibrarySection] = []
    var counts: ParseRecordCounts = ParseRecordCounts()
    var selectedDetailRows: [HistoryDetailRow]?
    var resolvedAsset: ResolvedMediaAsset?
    var isLoading: Bool = false

    init(
        library: any Library = FakeLibrary(),
        mediaSaver: any MediaSaver = FakeMediaSaver(),
        muxer: any Muxer = FakeMuxer(),
        initialSectionID: Int64? = nil
    ) {
        self.library = library
        self.mediaSaver = mediaSaver
        self.muxer = muxer
        self.selectedSectionID = initialSectionID
    }

    func reload() async {
        isLoading = true
        defer { isLoading = false }
        sections = await library.sections()
        counts = await library.parseCounts()
        historyItems = await library.searchHistory(query: searchQuery, sectionID: selectedSectionID)
        parseRecords = await library.listParseRecords(
            query: searchQuery,
            kind: nil,
            sectionID: selectedSectionID,
            limit: 500
        )
    }

    func loadDetails(for item: HistoryItem) async throws {
        var mediaJSON = "{}"
        let asset = await mediaSaver.resolveAsset(savedURI: item.savedURI)
        if case .localFile(let url) = asset,
           let info = try? await muxer.inspectMedia(at: url),
           let data = try? JSONEncoder().encode(info),
           let text = String(data: data, encoding: .utf8) {
            mediaJSON = text
        }
        selectedDetailRows = try await library.historyDetails(
            id: item.id,
            mediaInfoJSON: mediaJSON,
            locationLabel: item.savedURI
        )
    }

    func resolveOpenAsset(for item: HistoryItem) async -> ResolvedMediaAsset {
        let asset = await mediaSaver.resolveAsset(savedURI: item.savedURI)
        resolvedAsset = asset
        return asset
    }

    func renameHistory(id: Int64, title: String) async throws {
        try await library.renameHistory(id: id, title: title)
        await reload()
    }

    func moveHistory(id: Int64, sectionID: Int64?) async throws {
        try await library.moveHistory(id: id, sectionID: sectionID)
        await reload()
    }

    func deleteHistory(id: Int64) async throws {
        try await library.deleteHistory(id: id)
        await reload()
    }

    func createSection(name: String, iconName: String, kind: SectionKind) async throws {
        _ = try await library.createSection(name: name, iconName: iconName, kind: kind)
        await reload()
    }

    func deleteSection(id: Int64) async throws {
        _ = try await library.deleteSection(id: id)
        await reload()
    }
}
