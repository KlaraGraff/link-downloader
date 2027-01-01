import Foundation
#if canImport(Photos)
import Photos
#endif

public enum PhotoDeleteAccess: Sendable, Equatable {
    case full
    /// Only some items are visible, so "not found" does not mean "deleted".
    case limited
    case denied
}

/// Injectable, so tests never reach the real Photos library.
public protocol PhotoDeleting: Sendable {
    /// Asks the user the first time.
    func requestAccess() async -> PhotoDeleteAccess
    /// The items that can be seen; the value tells whether the app may delete the item.
    func lookup(_ ids: [String]) async -> [String: Bool]
    /// All or nothing, after the system's own question. Throws `PhotoDeletionCancelled` when the user says no.
    func delete(_ ids: [String]) async throws
}

public struct PhotoDeletionCancelled: Error, Sendable {
    public init() {}
}

#if canImport(Photos)
public struct SystemPhotoDeleter: PhotoDeleting {
    public init() {}

    public func requestAccess() async -> PhotoDeleteAccess {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        switch status {
        case .authorized: return .full
        case .limited: return .limited
        default: return .denied
        }
    }

    public func lookup(_ ids: [String]) async -> [String: Bool] {
        await Task.detached(priority: .userInitiated) {
            var found: [String: Bool] = [:]
            Self.fetch(ids).enumerateObjects { asset, _, _ in
                found[asset.localIdentifier] = asset.canPerform(.delete)
            }
            return found
        }.value
    }

    public func delete(_ ids: [String]) async throws {
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(Self.fetch(ids))
            }
        } catch let error as PHPhotosError where error.code == .userCancelled {
            throw PhotoDeletionCancelled()
        }
    }

    private static func fetch(_ ids: [String]) -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        return PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
    }
}
#endif

/// What deleting some history records would touch.
public struct HistoryRemovalPlan: Sendable, Identifiable {
    struct File: Sendable {
        let url: URL
        let identity: String
    }

    struct Entry: Sendable {
        let item: HistoryItem
        var photoIDs: [String] = []
        var files: [File] = []
        /// An older version kept only the first saved item of this picture post. Its originals are left alone.
        var isIncomplete = false

        var hasOriginals: Bool { !photoIDs.isEmpty || !files.isEmpty }
    }

    public let id = UUID()
    let entries: [Entry]

    public var count: Int { entries.count }
    public var hasOriginals: Bool { entries.contains(where: \.hasOriginals) }
    public var hasPhotos: Bool { entries.contains { !$0.photoIDs.isEmpty } }
    /// Records whose originals exist only in the app's folder, where a delete is final.
    public var filesOnlyCount: Int { entries.filter { $0.photoIDs.isEmpty && !$0.files.isEmpty }.count }
    public var incompleteCount: Int { entries.filter(\.isIncomplete).count }
}

public struct HistoryRemovalOutcome: Sendable {
    public enum Stop: Sendable, Equatable {
        case cancelled
        case noPhotoAccess
    }

    /// Set when nothing at all was touched.
    public var stopped: Stop?
    public var removedCount = 0
    /// Their originals were gone before.
    public var alreadyGoneCount = 0
    /// Could not be deleted; these records stay.
    public var kept: [HistoryItem] = []
}

/// Deletes history records, and their originals when asked to. A record goes only after its originals are gone.
public struct HistoryRemover: Sendable {
    private let library: any Library
    private let photos: any PhotoDeleting
    private let paths: StoragePaths

    public init(library: any Library, photos: any PhotoDeleting, paths: StoragePaths) {
        self.library = library
        self.photos = photos
        self.paths = paths
    }

    public func plan(for items: [HistoryItem]) async throws -> HistoryRemovalPlan {
        let outputs = try await library.historyOutputs(ids: items.map(\.id))
        return HistoryRemovalPlan(entries: items.map { item in
            var entry = HistoryRemovalPlan.Entry(item: item)
            let known = outputs[item.id] ?? []
            // Any picture post counts: even one with a single picture can have saved its Live video as a second item.
            if known.isEmpty, item.itemCount > 0 {
                entry.isIncomplete = true
                return entry
            }
            let saved = known.isEmpty ? [(item.savedURI, "")] : known.map { ($0.uri, $0.identity) }
            for (uri, identity) in saved {
                if uri.hasPrefix("photos://") {
                    let id = String(uri.dropFirst("photos://".count))
                    if !id.isEmpty { entry.photoIDs.append(id) }
                } else if let url = fileURL(uri) {
                    entry.files.append(.init(url: url, identity: identity))
                }
            }
            return entry
        })
    }

    public func remove(_ plan: HistoryRemovalPlan, originals: Bool) async -> HistoryRemovalOutcome {
        var outcome = HistoryRemovalOutcome()
        var kept = Set<Int64>()
        var gone = Set<Int64>()

        if originals {
            let withPhotos = plan.entries.filter { !$0.photoIDs.isEmpty }
            if !withPhotos.isEmpty {
                let access = await photos.requestAccess()
                guard access != .denied else { return stopped(.noPhotoAccess, plan) }
                let found = await photos.lookup(withPhotos.flatMap(\.photoIDs))
                var targets: [String] = []
                for entry in withPhotos {
                    let missing = entry.photoIDs.filter { found[$0] == nil }
                    if entry.photoIDs.contains(where: { found[$0] == false }) || (access == .limited && !missing.isEmpty) {
                        kept.insert(entry.item.id)
                        continue
                    }
                    if !missing.isEmpty { gone.insert(entry.item.id) }
                    targets += entry.photoIDs.filter { found[$0] == true }
                }
                if !targets.isEmpty {
                    do {
                        try await photos.delete(targets)
                    } catch is PhotoDeletionCancelled {
                        return stopped(.cancelled, plan)
                    } catch {
                        kept.formUnion(withPhotos.map(\.item.id))
                    }
                }
            }
            for entry in plan.entries where !kept.contains(entry.item.id) {
                // Nothing to look for, for example an address from another system.
                if !entry.hasOriginals, !entry.isIncomplete { kept.insert(entry.item.id) }
                for file in entry.files {
                    switch await delete(file, savedAt: entry.item.createdAt) {
                    case .deleted: break
                    case .gone: gone.insert(entry.item.id)
                    case .failed: kept.insert(entry.item.id)
                    }
                }
            }
        }

        for entry in plan.entries {
            if !kept.contains(entry.item.id), (try? await library.deleteHistory(id: entry.item.id)) != nil {
                outcome.removedCount += 1
                if gone.contains(entry.item.id) { outcome.alreadyGoneCount += 1 }
            } else {
                outcome.kept.append(entry.item)
            }
        }
        return outcome
    }

    private func stopped(_ reason: HistoryRemovalOutcome.Stop, _ plan: HistoryRemovalPlan) -> HistoryRemovalOutcome {
        HistoryRemovalOutcome(stopped: reason, kept: plan.entries.map(\.item))
    }

    private func fileURL(_ uri: String) -> URL? {
        let current = paths.relocatedSavedURI(uri)
        if current.hasPrefix("/") { return URL(fileURLWithPath: current) }
        guard let url = URL(string: current), url.isFileURL else { return nil }
        return url
    }

    private enum FileResult { case deleted, gone, failed }

    /// Only a plain file inside the app's visible folder, and only the one this record saved.
    private func delete(_ file: HistoryRemovalPlan.File, savedAt: Date) async -> FileResult {
        await Task.detached(priority: .userInitiated) { [root = paths.documentsVisibleRoot] in
            let manager = FileManager.default
            let folder = file.url.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard (folder + "/").hasPrefix(root.resolvingSymlinksInPath().path + "/") else { return .failed }
            guard let info = try? manager.attributesOfItem(atPath: file.url.path) else {
                return manager.fileExists(atPath: file.url.path) ? .failed : .gone
            }
            guard info[.type] as? FileAttributeType == .typeRegular,
                  Self.isSame(file, created: info[.creationDate] as? Date, savedAt: savedAt) else { return .failed }
            return (try? manager.removeItem(at: file.url)) == nil ? .failed : .deleted
        }.value
    }

    /// A later download can take the name of a file the user deleted. The inode is not compared: it changes
    /// when a backup is restored to another phone.
    private static func isSame(_ file: HistoryRemovalPlan.File, created: Date?, savedAt: Date) -> Bool {
        guard let created else { return false }
        if let known = file.identity.split(separator: ":").last.flatMap({ Double($0) }) {
            return abs(created.timeIntervalSince1970 - known) < 1
        }
        return created <= savedAt.addingTimeInterval(5)
    }
}
