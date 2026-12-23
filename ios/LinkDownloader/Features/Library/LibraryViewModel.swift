import CoreKit
import Foundation
import MediaKit
import Observation
import Photos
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
    var errorMessage: String?

    private var previousActiveSectionKind: SectionKind?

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

    func reload() async {
        isLoading = true
        defer { isLoading = false }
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

        sections = await fetchedSections
        applySectionModeIfNeeded()
        counts = await fetchedCounts
        historyItems = await fetchedHistory
        parseRecords = await fetchedParses
        errorMessage = nil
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
    func prepareExport(for item: HistoryItem) async throws -> PreparedMediaExport {
        isPreparingExport = true
        defer { isPreparingExport = false }

        let asset = await mediaSaver.resolveAsset(savedURI: item.savedURI)
        let safeBase = mediaSaver.safeFilename(item.title, maxLength: 80)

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
            let exported = try await exportPhotoLibraryAsset(localIdentifier: localIdentifier, fallbackBaseName: safeBase)
            return exported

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

    func deleteHistory(id: Int64) async throws {
        try await library.deleteHistory(id: id)
        await reload()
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

    private func exportPhotoLibraryAsset(localIdentifier: String, fallbackBaseName: String) async throws -> PreparedMediaExport {
        try await Task.detached(priority: .utility) {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
            guard let asset = fetched.firstObject else {
                throw CocoaError(.fileNoSuchFile)
            }
            let resources = PHAssetResource.assetResources(for: asset)
            let preferred = resources.first { $0.type == .video || $0.type == .fullSizeVideo }
                ?? resources.first { $0.type == .photo || $0.type == .fullSizePhoto }
                ?? resources.first
            guard let resource = preferred else {
                throw CocoaError(.fileReadUnknown)
            }

            let utType = UTType(resource.uniformTypeIdentifier) ?? .data
            let ext = utType.preferredFilenameExtension ?? (asset.mediaType == .video ? "mp4" : "jpg")
            let filename = fallbackBaseName.hasSuffix(".\(ext)") ? fallbackBaseName : "\(fallbackBaseName).\(ext)"
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("export-\(UUID().uuidString)")
                .appendingPathExtension(ext)

            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: resource, toFile: tempURL, options: options) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }

            return PreparedMediaExport(
                fileURL: tempURL,
                suggestedFilename: filename,
                contentType: utType,
                shouldDeleteTempFileOnCompletion: true
            )
        }.value
    }
}
