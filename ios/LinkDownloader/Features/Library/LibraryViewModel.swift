import CoreKit
import Foundation
import MediaKit
import Observation
import UniformTypeIdentifiers

enum LibraryDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case downloads = "下载记录"
    case parses = "解析记录"

    var id: String { rawValue }
}

/// Prepared payload for native SwiftUI `.fileExporter`.
struct PreparedMediaExport: Identifiable, Sendable {
    let id = UUID()
    let fileURL: URL
    let suggestedFilename: String
    let contentType: UTType
    let shouldDeleteTempFileOnCompletion: Bool

    /// A temporary copy lives alone in its own folder.
    func removeTemporaryCopy() {
        guard shouldDeleteTempFileOnCompletion else { return }
        let folder = fileURL.deletingLastPathComponent()
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
    }
}

/// ViewModel contract for `LibraryView` (owned and completed by WO-06).
@Observable
@MainActor
final class LibraryViewModel {
    private let library: any Library
    private let mediaSaver: any MediaSaver
    private let muxer: any Muxer
    private let remover: HistoryRemover
    private let removal: HistoryRemovalState

    var mode: LibraryDisplayMode = .downloads
    var selectedSectionID: Int64?
    var selectedParseKind: SectionKind?
    var searchQuery: String = ""
    var historyItems: [HistoryItem] = []
    var parseRecords: [ParseRecord] = []
    var sections: [LibrarySection] = []
    var counts: ParseRecordCounts = ParseRecordCounts()
    var selectedDetailRows: [HistoryDetailRow]?
    var selectedDetailMediaInfo: MediaFileInfo?
    var isLoadingDetails: Bool = false
    var detailErrorMessage: String?
    var resolvedAsset: ResolvedMediaAsset?
    var isLoading: Bool = false
    var isPreparingExport: Bool = false
    /// Why the last load failed. The lists are empty then, but that says nothing about the history.
    var errorMessage: String?
    /// False until the history was read once; until then empty lists and zero counts mean nothing.
    private(set) var hasLoaded = false
    private var loadNumber = 0

    private(set) var isSelecting = false
    /// Only ever holds records the user can see in the list.
    private(set) var selectedIDs: Set<Int64> = []
    var isRemoving: Bool { removal.isRunning }

    private var previousActiveSectionKind: SectionKind?

    init(
        library: any Library = FakeLibrary(),
        mediaSaver: any MediaSaver = FakeMediaSaver(),
        muxer: any Muxer = FakeMuxer(),
        photoDeleter: any PhotoDeleting = FakePhotoDeleter(),
        paths: StoragePaths = .temporary(root: FileManager.default.temporaryDirectory),
        removal: HistoryRemovalState? = nil,
        initialSectionID: Int64? = nil
    ) {
        self.library = library
        self.mediaSaver = mediaSaver
        self.muxer = muxer
        self.removal = removal ?? HistoryRemovalState()
        remover = HistoryRemover(library: library, photos: photoDeleter, paths: paths)
        self.selectedSectionID = initialSectionID
    }

    /// Visible sections shown in the filter strip (excludes hidden built-in sections).
    var visibleSections: [LibrarySection] {
        sections.filter { !$0.isHidden }
    }

    var activeSection: LibrarySection? {
        guard let selectedSectionID else { return nil }
        return sections.first { $0.id == selectedSectionID }
    }

    var isPanSectionActive: Bool {
        activeSection?.kind == .pan
    }

    func selectSection(_ sectionID: Int64?) {
        selectedSectionID = sectionID
        applySectionModeIfNeeded()
        if mode != .downloads { endSelecting() }
    }

    private func applySectionModeIfNeeded() {
        let currentKind = activeSection?.kind
        defer { previousActiveSectionKind = currentKind }
        if currentKind == .pan {
            mode = .parses
        } else if previousActiveSectionKind == .pan && currentKind != .pan {
            mode = .downloads
        }
    }

    func sectionName(for sectionID: Int64?) -> String? {
        guard let sectionID else { return nil }
        return sections.first { $0.id == sectionID }?.name
    }

    enum EmptyPage: Equatable { case loading, failed(String), noRecords }

    /// What the page shows while the chosen list has no rows.
    func emptyPage(engineReady: Bool) -> EmptyPage? {
        guard mode == .downloads ? historyItems.isEmpty : parseRecords.isEmpty else { return nil }
        guard engineReady else { return .loading }
        if let errorMessage { return .failed(errorMessage) }
        guard hasLoaded else { return .loading }
        return isLoading ? nil : .noRecords
    }

    /// The app can open on this page before the engine that reads the history runs.
    func loadIfNeeded(engineReady: Bool) async {
        guard engineReady, !hasLoaded else { return }
        await reload()
    }

    func reload() async {
        loadNumber += 1
        let number = loadNumber
        isLoading = true
        defer { if number == loadNumber { isLoading = false } }
        let query = searchQuery
        let sectionID = selectedSectionID
        let parseKind = selectedParseKind

        async let fetchedSections = library.sections()
        async let fetchedCounts = library.parseCounts()
        async let fetchedHistory = library.searchHistory(query: query, sectionID: sectionID)
        async let fetchedParses = library.listParseRecords(
            query: query,
            kind: parseKind,
            sectionID: sectionID,
            limit: 500
        )

        do {
            let loaded = try await (fetchedSections, fetchedCounts, fetchedHistory, fetchedParses)
            // A newer load has the newer answer, also when this one is slower.
            guard number == loadNumber else { return }
            (sections, counts, historyItems, parseRecords) = loaded
            applySectionModeIfNeeded()
            hasLoaded = true
            errorMessage = nil
        } catch {
            guard number == loadNumber else { return }
            // Rows of another search or section must not stay under the new one.
            historyItems = []
            parseRecords = []
            errorMessage = error.localizedDescription
        }
        selectedIDs.formIntersection(historyItems.map(\.id))
        if mode != .downloads { endSelecting() }
    }

    func loadDetails(for item: HistoryItem) async throws {
        isLoadingDetails = true
        detailErrorMessage = nil
        selectedDetailRows = nil
        selectedDetailMediaInfo = nil
        defer { isLoadingDetails = false }

        do {
            var mediaJSON = "{}"
            var inspectedInfo: MediaFileInfo?
            let asset = await mediaSaver.resolveAsset(savedURI: item.savedURI)
            if case .localFile(let url) = asset {
                if let info = try? await muxer.inspectMedia(at: url) {
                    inspectedInfo = info
                    if let data = try? JSONEncoder().encode(info),
                       let text = String(data: data, encoding: .utf8) {
                        mediaJSON = text
                    }
                }
            }
            selectedDetailMediaInfo = inspectedInfo
            let locationLabel = formattedLocationLabel(for: item, asset: asset)
            selectedDetailRows = try await library.historyDetails(
                id: item.id,
                mediaInfoJSON: mediaJSON,
                locationLabel: locationLabel
            )
        } catch {
            detailErrorMessage = error.localizedDescription
            throw error
        }
    }

    func resolveOpenAsset(for item: HistoryItem) async -> ResolvedMediaAsset {
        let asset = await mediaSaver.resolveAsset(savedURI: item.savedURI)
        resolvedAsset = asset
        return asset
    }

    /// Everything the app's player can't show, including a video this device can't decode, stays in Quick Look.
    static func opensInPlayer(_ url: URL) async -> Bool {
        guard RootMediaPresenter.playableExtensions.contains(url.pathExtension.lowercased()) else { return false }
        return await NativeMediaSaver.defaultPlayabilityCheck(for: url)
    }

    /// Prepares a file URL suitable for `.fileExporter` without blocking the main thread.
    func prepareExport(
        for item: HistoryItem,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> PreparedMediaExport {
        isPreparingExport = true
        defer { isPreparingExport = false }

        let safeBase = mediaSaver.safeFilename(item.title, maxLength: 80)
        // Asked directly, so a missing item can be told apart from missing access.
        if item.savedURI.hasPrefix("photos://") {
            return try await PhotoExport.run(localIdentifier: String(item.savedURI.dropFirst("photos://".count)),
                                             baseName: safeBase, onProgress: onProgress)
        }
        let asset = await mediaSaver.resolveAsset(savedURI: item.savedURI)

        switch asset {
        case .localFile(let url):
            let ext = url.pathExtension
            let contentType = UTType(filenameExtension: ext) ?? .data
            let filename = ext.isEmpty ? safeBase : (safeBase.hasSuffix(".\(ext)") ? safeBase : "\(safeBase).\(ext)")
            return PreparedMediaExport(
                fileURL: url,
                suggestedFilename: filename,
                contentType: contentType,
                shouldDeleteTempFileOnCompletion: false
            )

        case .photoLibrary(let localIdentifier):
            return try await PhotoExport.run(localIdentifier: localIdentifier, baseName: safeBase, onProgress: onProgress)

        case .missing:
            throw CocoaError(.fileNoSuchFile)
        }
    }

    // MARK: - History CRUD

    func renameHistory(id: Int64, title: String) async throws {
        try await library.renameHistory(id: id, title: title.trimmingCharacters(in: .whitespacesAndNewlines))
        await reload()
    }

    func moveHistory(id: Int64, sectionID: Int64?) async throws {
        try await library.moveHistory(id: id, sectionID: sectionID)
        await reload()
    }

    // MARK: - Selecting and deleting downloads

    var selectedItems: [HistoryItem] { historyItems.filter { selectedIDs.contains($0.id) } }
    var isEverythingSelected: Bool { !historyItems.isEmpty && selectedIDs.count == historyItems.count }

    func beginSelecting(_ item: HistoryItem? = nil) {
        isSelecting = true
        selectedIDs = item.map { [$0.id] } ?? []
    }

    func endSelecting() {
        isSelecting = false
        selectedIDs = []
    }

    func toggleSelection(_ item: HistoryItem) {
        if selectedIDs.remove(item.id) == nil { selectedIDs.insert(item.id) }
    }

    func toggleSelectAll() {
        selectedIDs = isEverythingSelected ? [] : Set(historyItems.map(\.id))
    }

    func removalPlan(for items: [HistoryItem]) async throws -> HistoryRemovalPlan {
        try await remover.plan(for: items)
    }

    /// Nil while another delete is still running.
    func remove(_ plan: HistoryRemovalPlan, originals: Bool) async -> HistoryRemovalOutcome? {
        guard !removal.isRunning else { return nil }
        removal.isRunning = true
        defer { removal.isRunning = false }
        let outcome = await remover.remove(plan, originals: originals)
        await reload()
        if outcome.stopped == nil, outcome.kept.isEmpty { endSelecting() }
        return outcome
    }

    func clearHistory() async throws {
        try await library.clearHistory()
        await reload()
    }

    // MARK: - Parse Record CRUD

    func renameParseRecord(id: Int64, title: String) async throws {
        try await library.renameParseRecord(id: id, title: title.trimmingCharacters(in: .whitespacesAndNewlines))
        await reload()
    }

    func moveParseRecord(id: Int64, sectionID: Int64?) async throws {
        try await library.moveParseRecord(id: id, sectionID: sectionID)
        await reload()
    }

    func deleteParseRecord(id: Int64) async throws {
        try await library.deleteParseRecord(id: id)
        await reload()
    }

    func clearParseRecords(kind: SectionKind? = nil) async throws {
        try await library.clearParseRecords(kind: kind)
        await reload()
    }

    // MARK: - Section CRUD

    func createSection(name: String, iconName: String, kind: SectionKind) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = try await library.createSection(name: trimmed, iconName: iconName, kind: kind)
        await reload()
    }

    func updateSection(id: Int64, name: String, iconName: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try await library.updateSection(id: id, name: trimmed, iconName: iconName)
        await reload()
    }

    func setSectionHidden(id: Int64, hidden: Bool) async throws {
        try await library.setSectionHidden(id: id, hidden: hidden)
        if hidden && selectedSectionID == id {
            selectedSectionID = nil
        }
        await reload()
    }

    func deleteSection(id: Int64) async throws {
        let deleted = try await library.deleteSection(id: id)
        if deleted && selectedSectionID == id {
            selectedSectionID = nil
        }
        await reload()
    }

    // MARK: - Formatting & Helpers

    func formattedLocationLabel(for item: HistoryItem, asset: ResolvedMediaAsset) -> String {
        if !item.exists {
            return "文件已被删除或移动"
        }
        switch asset {
        case .photoLibrary:
            return "系统相册"
        case .localFile(let url):
            return url.lastPathComponent.isEmpty ? item.savedURI : "「文件」App / \(url.lastPathComponent)"
        case .missing:
            return item.savedURI.isEmpty ? "未知位置" : item.savedURI
        }
    }

    enum ShareSource: Equatable {
        case file(URL)
        /// Only the first item of a post with several is known; `count` tells how many there were.
        case photos(count: Int)
    }

    /// What "分享" sends. Nil when the record has no saved file; the link is offered on its own.
    static func shareSource(for item: HistoryItem) -> ShareSource? {
        guard item.exists else { return nil }
        if item.savedURI.hasPrefix("photos://") { return .photos(count: max(1, item.itemCount)) }
        if let url = URL(string: item.savedURI), url.isFileURL { return .file(url) }
        return nil
    }

    static func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        return bytes.formatted(.byteCount(style: .file))
    }

    enum ReparseRoute: Equatable, Sendable {
        case home(url: String, autoSubmit: Bool)
        case pan(url: String)
        case telegram(url: String)
    }

    static func reparseRoute(sourceURL: String, kind: SectionKind, platform: String) -> ReparseRoute? {
        let trimmed = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if kind == .pan {
            let lowerURL = trimmed.lowercased()
            let lowerPlatform = platform.lowercased()
            if lowerPlatform.contains("telegram") || lowerURL.contains("t.me/") || lowerURL.contains("tg://") {
                return .telegram(url: trimmed)
            }
            return .pan(url: trimmed)
        }
        return .home(url: trimmed, autoSubmit: true)
    }

    static func canFetchComments(platform: String, sourceURL: String) -> Bool {
        let trimmed = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return HomeFormatting.supportsComments(platform: platform, url: trimmed)
    }
}
