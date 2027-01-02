import AVFoundation
import CryptoKit
import Foundation
import os
#if canImport(Photos)
import Photos
#endif

/// Errors produced by `NativeMediaSaver`.
public enum MediaSaverError: Error, Sendable, Equatable, LocalizedError {
    case sourceFileMissing(String)
    case photoLibraryPermissionDenied
    case photoAssetCreationFailed(String)
    case photoCommitUncertain
    case emptyGallery

    public var errorDescription: String? {
        switch self {
        case .sourceFileMissing(let path):
            return "找不到待保存的媒体文件：\(path)"
        case .photoLibraryPermissionDenied:
            return "没有相册添加权限，请在系统设置中允许访问照片"
        case .photoAssetCreationFailed(let detail):
            return "保存到系统相册失败：\(detail)"
        case .photoCommitUncertain:
            return "无法确认上次是否已保存到系统相册，请检查相册以免重复保存"
        case .emptyGallery:
            return "没有可保存的图片或实况照片"
        }
    }
}

/// Injectable Photos backend so unit tests never trigger OS photo permission alerts.
/// `originalFilename` becomes the asset's filename in Photos (shown when exporting, sharing or AirDropping);
/// nil keeps the source file's own name.
public protocol PhotoLibraryBackend: Sendable {
    func saveVideo(at fileURL: URL, originalFilename: String?) async throws -> String
    func saveImage(at fileURL: URL, originalFilename: String?) async throws -> String
    func assetExists(localIdentifier: String) async -> Bool
}

protocol PhotoReceiptLookup: PhotoLibraryBackend {
    /// nil means Photos cannot verify presence or absence.
    func lookupReceipt(_ id: String) async -> Bool?
}

/// Default `PHPhotoLibrary` implementation requesting `.addOnly` authorization (PLAN.md §7 / §15.4).
public struct SystemPhotoLibraryBackend: PhotoLibraryBackend, PhotoReceiptLookup {
    public init() {}

    public func saveVideo(at fileURL: URL, originalFilename: String?) async throws -> String {
        #if canImport(Photos)
        try await ensureAddOnlyAuthorization()
        return try await performCreation {
            Self.createAsset(type: .video, fileURL: fileURL, originalFilename: originalFilename)
        }
        #else
        throw MediaSaverError.photoAssetCreationFailed("当前平台不支持系统相册")
        #endif
    }

    public func saveImage(at fileURL: URL, originalFilename: String?) async throws -> String {
        #if canImport(Photos)
        try await ensureAddOnlyAuthorization()
        return try await performCreation {
            Self.createAsset(type: .photo, fileURL: fileURL, originalFilename: originalFilename)
        }
        #else
        throw MediaSaverError.photoAssetCreationFailed("当前平台不支持系统相册")
        #endif
    }

    public func assetExists(localIdentifier: String) async -> Bool {
        #if canImport(Photos)
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            // Under `.addOnly` we cannot read PHAssets back; treat non-empty IDs as present.
            return !localIdentifier.isEmpty
        }
        return await Task.detached(priority: .utility) {
            PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).count > 0
        }.value
        #else
        return false
        #endif
    }

    // A limited-library miss cannot establish deletion.
    func lookupReceipt(_ id: String) async -> Bool? {
        #if canImport(Photos)
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if access == .authorized || access == .limited {
            let found = await Task.detached(priority: .utility) {
                PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).count > 0
            }.value
            if found || access == .authorized { return found }
        }
        #endif
        return nil
    }

    #if canImport(Photos)
    /// Without `originalFilename` Photos names the asset after the temp file (e.g. `merged.mp4`),
    /// which then shows up as "merged 2.mp4" etc. when exported or shared.
    private static func createAsset(type: PHAssetResourceType, fileURL: URL, originalFilename: String?) -> String? {
        let request = PHAssetCreationRequest.forAsset()
        let options = PHAssetResourceCreationOptions()
        if let originalFilename, !originalFilename.isEmpty {
            options.originalFilename = originalFilename
        }
        request.addResource(with: type, fileURL: fileURL, options: options)
        return request.placeholderForCreatedAsset?.localIdentifier
    }

    private func ensureAddOnlyAuthorization() async throws {
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch current {
        case .authorized, .limited:
            return
        case .notDetermined:
            let granted = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard granted == .authorized || granted == .limited else {
                throw MediaSaverError.photoLibraryPermissionDenied
            }
        case .denied, .restricted:
            throw MediaSaverError.photoLibraryPermissionDenied
        @unknown default:
            throw MediaSaverError.photoLibraryPermissionDenied
        }
    }

    static func creationResult(success: Bool, identifier: String?, error: Error?) -> Result<String, MediaSaverError> {
        if !success, let error {
            return .failure(.photoAssetCreationFailed(error.localizedDescription))
        }
        guard success, error == nil, let identifier, !identifier.isEmpty else {
            return .failure(.photoCommitUncertain)
        }
        return .success(identifier)
    }

    private func performCreation(_ createPlaceholder: @escaping @Sendable () -> String?) async throws -> String {
        let record = NativeMediaSaver.recordPlaceholder
        return try await withCheckedThrowingContinuation { continuation in
            var createdID: String?
            PHPhotoLibrary.shared().performChanges({
                createdID = createPlaceholder()
                if let id = createdID, !id.isEmpty { record?(id) }
            }, completionHandler: { success, error in
                continuation.resume(with: Self.creationResult(success: success, identifier: createdID, error: error))
            })
        }
    }
    #endif
}

/// Native iOS media saver implementing `MediaSaver` (PLAN.md §7 / §9 / §15.4).
/// Writes videos/images to Photos (`.addOnly`) and/or `Documents/链接解析下载器/<分类>/`,
/// automatically falling back to Files when the media codec is not playable on this device.
public final class NativeMediaSaver: MediaSaver, @unchecked Sendable {
    public typealias PlayabilityChecker = @Sendable (URL) async -> Bool
    public typealias LivePhotoSaver = @Sendable (LivePhotoPairPath) async throws -> String

    private static let imageExtensions: Set<String> = ["gif", "jpg", "jpeg", "png", "webp", "heic", "heif", "avif"]
    private static let audioOnlyExtensions: Set<String> = ["m4a", "mp3", "aac", "flac", "wav", "ogg", "opus"]
    private static let bookExtensions: Set<String> = ["txt", "epub"]

    private let paths: StoragePaths
    private let photoLibrary: any PhotoLibraryBackend
    private let playabilityChecker: PlayabilityChecker
    private let livePhotoSaver: LivePhotoSaver?

    public init(
        paths: StoragePaths = .live(),
        photoLibrary: any PhotoLibraryBackend = SystemPhotoLibraryBackend(),
        playabilityChecker: @escaping PlayabilityChecker = { await NativeMediaSaver.defaultPlayabilityCheck(for: $0) },
        livePhotoSaver: LivePhotoSaver? = nil
    ) {
        self.paths = paths
        self.photoLibrary = photoLibrary
        self.playabilityChecker = playabilityChecker
        self.livePhotoSaver = livePhotoSaver
    }

    // Capture before detaching. Quality fallback clears the transfer directory, so the
    // journal lives separately and is removed by the queue only at terminal cleanup.
    @TaskLocal static var saveTaskID: String?
    @TaskLocal static var approvedRetry = false
    @TaskLocal public static var recordPlaceholder: (@Sendable (String) -> Void)?
    private static let provisional = "pending:"

    static func receiptDirectory(paths: StoragePaths, taskID: String) -> URL {
        let key = SHA256.hash(data: Data(taskID.utf8)).map { String(format: "%02x", $0) }.joined()
        return paths.applicationSupport.appendingPathComponent("PhotosRetries/tasks/\(key)/.photos-receipts")
    }

    // Only used to explain an expired selection. Never authorize a download or save from a receipt.
    static func hasPendingPhotoCommit(paths: StoragePaths, taskID: String) -> Bool {
        let directory = receiptDirectory(paths: paths, taskID: taskID)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles
        ) else { return false }
        return files.contains { file in
            let item = file.lastPathComponent
            guard item == "primary" || item.hasPrefix("file-") || item.hasPrefix("live-") else { return false }
            guard let value = try? String(contentsOf: file, encoding: .utf8) else { return false }
            return (value.isEmpty || value.hasPrefix(provisional))
                && Receipts.unwritten.withLock { $0[directory.path]?[item] == nil }
        }
    }

    static func clearReceipts(paths: StoragePaths, taskID: String) {
        let directory = receiptDirectory(paths: paths, taskID: taskID)
        Receipts.unwritten.withLock { $0[directory.path] = nil }
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
    }

    private struct Receipts {
        // Only populated on failed writes. A new saver in the same process can finish
        // recording the confirmed ID without issuing another PhotoKit change request.
        static let unwritten = OSAllocatedUnfairLock(initialState: [String: [String: String]]())
        let directory: URL
        let standalone: Bool

        let approved: Bool

        init(paths: StoragePaths, taskID: String?, approved: Bool, sources: [String]) throws {
            self.approved = approved
            standalone = taskID == nil
            if let taskID {
                directory = NativeMediaSaver.receiptDirectory(paths: paths, taskID: taskID)
            } else {
                let key = SHA256.hash(data: try JSONEncoder().encode(sources))
                    .map { String(format: "%02x", $0) }.joined()
                directory = paths.applicationSupport.appendingPathComponent("PhotosRetries/\(key)")
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func save(_ item: String, library: any PhotoLibraryBackend,
                  create: () async throws -> String) async throws -> String {
            let url = directory.appendingPathComponent(item)
            if let id = Self.unwritten.withLock({ $0[directory.path]?[item] }) {
                try Data(id.utf8).write(to: url, options: .atomic)
                Self.unwritten.withLock { $0[directory.path] = nil }
            }
            let existing: String?
            do {
                existing = try String(contentsOf: url, encoding: .utf8)
            } catch CocoaError.fileReadNoSuchFile {
                existing = nil
            }
            if existing == "", !approved { throw MediaSaverError.photoCommitUncertain }
            if let value = existing, !value.isEmpty {
                let pending = value.hasPrefix(provisional)
                let id = pending ? String(value.dropFirst(provisional.count)) : value
                guard !id.isEmpty else { throw MediaSaverError.photoCommitUncertain }
                let found: Bool?
                if let lookup = library as? any PhotoReceiptLookup {
                    found = await lookup.lookupReceipt(id)
                } else {
                    found = await library.assetExists(localIdentifier: id)
                }
                // A confirmed receipt survives restricted visibility. Only explicit
                // Save Again approval may replace an unverifiable placeholder.
                if found == nil && pending && !approved { throw MediaSaverError.photoCommitUncertain }
                if found ?? !pending {
                    if pending { try Data(id.utf8).write(to: url, options: .atomic) }
                    return id
                }
            }
            try Data().write(to: url, options: .atomic)
            // Open before requesting creation. The change block runs on PhotoKit's
            // queue, so capture the descriptor and flush before handing control back.
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            let id: String
            do {
                id = try await NativeMediaSaver.$recordPlaceholder.withValue({ placeholder in
                    let data = Data((provisional + placeholder).utf8)
                    do {
                        try handle.write(contentsOf: data)
                        try handle.synchronize()
                    } catch {
                        // Retry via replacement if the descriptor failed. Never
                        // discard a complete ID just because the flush failed.
                        if (try? Data(contentsOf: url)) != data { try? handle.truncate(atOffset: 0) }
                        try? data.write(to: url, options: .atomic)
                    }
                }) { try await create() }
            } catch MediaSaverError.photoCommitUncertain {
                // Keep the provisional ID or empty intent for recovery.
                throw MediaSaverError.photoCommitUncertain
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            guard !id.isEmpty else { throw MediaSaverError.photoCommitUncertain }
            do {
                try Data(id.utf8).write(to: url, options: .atomic)
            } catch {
                Self.unwritten.withLock { $0[directory.path, default: [:]][item] = id }
                throw error
            }
            return id
        }

        func finish() {
            if standalone { try? FileManager.default.removeItem(at: directory) }
        }
    }

    // MARK: - MediaSaver Protocol

    /// Sanitizes raw titles into safe filenames matching Android `Storage.safeName` & PLAN.md §15.4.
    /// Removes or converts `/:\?*"<>|` and control/newline characters without splitting emoji grapheme clusters.
    public func safeFilename(_ rawTitle: String, maxLength: Int = 80) -> String {
        let limit = max(1, maxLength)
        var text = rawTitle
            .replacingOccurrences(of: "|", with: "｜")
            .replacingOccurrences(of: ":", with: "：")
            .replacingOccurrences(of: "?", with: "？")

        // `.controlCharacters` also holds format chars; keep the emoji joiners (ZWJ/ZWNJ, flag tags) so
        // 👨‍👩‍👧‍👦 is not split, but still drop the rest (e.g. U+202E that could fake the extension).
        let forbidden = CharacterSet(charactersIn: "\\/*\"<>")
            .union(.newlines)
            .union(.controlCharacters)
            .subtracting(CharacterSet(charactersIn: "\u{200C}\u{200D}"))
            .subtracting(CharacterSet(charactersIn: UnicodeScalar(0xE0020)!...UnicodeScalar(0xE007F)!))

        let replacedScalars = text.unicodeScalars.map { scalar -> Character in
            if forbidden.contains(scalar) {
                return " "
            }
            return Character(scalar)
        }
        text = String(replacedScalars)

        // Collapse consecutive spaces into a single space.
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let trimmed = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
        let truncated = String(trimmed.prefix(limit))
            .trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
        return truncated.isEmpty ? "video" : truncated
    }

    public func saveVideo(
        fileURL: URL,
        suggestedFilename: String,
        destination: SaveDestination
    ) async throws -> SavedMediaResult {
        try await Task.detached(priority: .utility) { [self, taskID = Self.saveTaskID, approved = Self.approvedRetry] in
            let fm = FileManager.default
            guard fm.fileExists(atPath: fileURL.path) else {
                throw MediaSaverError.sourceFileMissing(fileURL.path)
            }
            let fileSize = Self.fileSize(at: fileURL)
            let ext = Self.effectiveExtension(suggestedFilename: suggestedFilename, fallbackURL: fileURL)
            let isImage = Self.imageExtensions.contains(ext)
            let isAudioOnly = Self.audioOnlyExtensions.contains(ext)
            let isBook = Self.bookExtensions.contains(ext)

            let effectiveDestination: SaveDestination
            let downgradedToFiles: Bool
            if isBook {
                effectiveDestination = .files // Photos takes no books, so this is not a change to report
                downgradedToFiles = false
            } else if isAudioOnly {
                effectiveDestination = .files
                downgradedToFiles = destination != .files
            } else if isImage {
                effectiveDestination = destination
                downgradedToFiles = false
            } else {
                let playable = await playabilityChecker(fileURL)
                if !playable && destination != .files {
                    // PLAN.md §7 / §15.4: Unplayable codecs (e.g. AV1 on older devices) downgrade to Files.
                    effectiveDestination = .files
                    downgradedToFiles = true
                } else {
                    effectiveDestination = destination
                    downgradedToFiles = false
                }
            }

            let safeFile = self.sanitizedFilenameWithExtension(suggestedFilename, defaultExtension: ext)

            switch effectiveDestination {
            case .files:
                let category: ExtraFileCategory = isBook ? .novels : .video
                let savedURL = try Self.copyToCategoryDir(
                    sourceURL: fileURL,
                    directory: paths.documentsCategoryDir(category),
                    filename: safeFile
                )
                let folder = "「文件」App / 链接解析下载器/\(category.rawValue)"
                let desc = downgradedToFiles ? "\(folder)（当前设备相册不支持此编码，已改存文件）" : folder
                return SavedMediaResult(
                    primaryURI: savedURL.absoluteString,
                    secondaryFileURL: nil,
                    locationDescription: desc,
                    fileSizeBytes: fileSize,
                    outputs: [SavedOutput(uri: savedURL.absoluteString, role: .main, format: ext)]
                )

            case .photos, .both:
                let receipts = try Receipts(paths: paths, taskID: taskID, approved: approved,
                                            sources: ["video", fileURL.path, safeFile])
                let directory = paths.documentsCategoryDir(.video)
                let staged = effectiveDestination == .both
                    ? try Self.stageCopy(sourceURL: fileURL, directory: directory) : nil
                defer { if let staged { try? fm.removeItem(at: staged) } }
                let localID = try await receipts.save("primary", library: photoLibrary) {
                    isImage
                        ? try await photoLibrary.saveImage(at: fileURL, originalFilename: safeFile)
                        : try await photoLibrary.saveVideo(at: fileURL, originalFilename: safeFile)
                }
                let secondaryURL = try staged.map { try Self.publish($0, directory: directory, filename: safeFile) }
                receipts.finish()
                var outputs = [SavedOutput(uri: "photos://\(localID)", role: .main, format: ext)]
                if let secondaryURL {
                    outputs.append(SavedOutput(uri: secondaryURL.absoluteString, role: .copy, format: ext))
                }
                return SavedMediaResult(
                    primaryURI: "photos://\(localID)",
                    secondaryFileURL: secondaryURL,
                    locationDescription: secondaryURL == nil ? "系统相册" : "系统相册 与 「文件」App",
                    fileSizeBytes: fileSize,
                    outputs: outputs
                )
            }
        }.value
    }

    public func saveGallery(
        files: [URL],
        livePhotoPairs: [LivePhotoPairPath],
        albumTitle: String?
    ) async throws -> SavedMediaResult {
        try await Task.detached(priority: .utility) { [self, taskID = Self.saveTaskID, approved = Self.approvedRetry] in
            guard !files.isEmpty || !livePhotoPairs.isEmpty else {
                throw MediaSaverError.emptyGallery
            }

            let sources = ["gallery"] + files.map(\.path) + livePhotoPairs.flatMap { [$0.photoURL.path, $0.videoURL.path] }
            let receipts = try Receipts(paths: paths, taskID: taskID, approved: approved, sources: sources)
            var outputs: [SavedOutput] = []
            var totalBytes: Int64 = 0

            for (index, fileURL) in files.enumerated() {
                guard FileManager.default.fileExists(atPath: fileURL.path) else {
                    throw MediaSaverError.sourceFileMissing(fileURL.path)
                }
                let ext = fileURL.pathExtension.lowercased()
                let localID = try await receipts.save("file-\(index)", library: photoLibrary) {
                    if Self.imageExtensions.contains(ext) || ext.isEmpty {
                        return try await photoLibrary.saveImage(at: fileURL, originalFilename: nil)
                    }
                    return try await photoLibrary.saveVideo(at: fileURL, originalFilename: nil)
                }
                outputs.append(SavedOutput(uri: "photos://\(localID)", role: .image, format: ext, number: outputs.count + 1))
                totalBytes += Self.fileSize(at: fileURL)
            }

            for (index, pair) in livePhotoPairs.enumerated() {
                guard FileManager.default.fileExists(atPath: pair.photoURL.path) else {
                    throw MediaSaverError.sourceFileMissing(pair.photoURL.path)
                }
                let localID = try await receipts.save("live-\(index)", library: photoLibrary) {
                    if let livePhotoSaver, FileManager.default.fileExists(atPath: pair.videoURL.path) {
                        let uri = try await livePhotoSaver(pair)
                        return uri.hasPrefix("photos://") ? String(uri.dropFirst("photos://".count)) : uri
                    }
                    return try await photoLibrary.saveImage(at: pair.photoURL, originalFilename: nil)
                }
                outputs.append(SavedOutput(uri: "photos://\(localID)", role: .image,
                                           format: pair.photoURL.pathExtension.lowercased(), number: outputs.count + 1))
                totalBytes += Self.fileSize(at: pair.photoURL)
                if FileManager.default.fileExists(atPath: pair.videoURL.path) {
                    totalBytes += Self.fileSize(at: pair.videoURL)
                }
            }

            receipts.finish()
            let location: String
            if let albumTitle, !albumTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                location = "系统相册「\(albumTitle)」"
            } else {
                location = "系统相册"
            }
            return SavedMediaResult(
                primaryURI: outputs.first?.uri ?? "photos://unknown",
                secondaryFileURL: nil,
                locationDescription: location,
                fileSizeBytes: totalBytes,
                outputs: outputs
            )
        }.value
    }

    public func saveExtra(fileURL: URL, category: ExtraFileCategory, filename: String) async throws -> URL {
        try await Task.detached(priority: .utility) { [self] in
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                throw MediaSaverError.sourceFileMissing(fileURL.path)
            }
            let ext = Self.effectiveExtension(suggestedFilename: filename, fallbackURL: fileURL)
            let safeFile = self.sanitizedFilenameWithExtension(filename, defaultExtension: ext)
            return try Self.copyToCategoryDir(
                sourceURL: fileURL,
                directory: paths.documentsCategoryDir(category),
                filename: safeFile
            )
        }.value
    }

    public func resolveAsset(savedURI: String) async -> ResolvedMediaAsset {
        if savedURI.hasPrefix("photos://") {
            let localID = String(savedURI.dropFirst("photos://".count))
            guard !localID.isEmpty else { return .missing }
            let exists = await photoLibrary.assetExists(localIdentifier: localID)
            return exists ? .photoLibrary(localIdentifier: localID) : .missing
        }

        return await Task.detached(priority: .utility) { [paths] in
            let uri = paths.relocatedSavedURI(savedURI)
            if let url = URL(string: uri), url.isFileURL {
                return FileManager.default.fileExists(atPath: url.path) ? .localFile(url) : .missing
            }
            if uri.hasPrefix("/") {
                let url = URL(fileURLWithPath: uri)
                return FileManager.default.fileExists(atPath: url.path) ? .localFile(url) : .missing
            }
            return .missing
        }.value
    }

    // MARK: - Helpers

    public static func defaultPlayabilityCheck(for fileURL: URL) async -> Bool {
        let asset = AVURLAsset(url: fileURL)
        do {
            return try await asset.load(.isPlayable)
        } catch {
            return false
        }
    }

    /// Longest final filename in UTF-8 bytes (APFS allows 255; leave room for " (n)" and Photos' own suffixes).
    static let maxFilenameBytes = 200

    /// Title-based filename: sanitized stem, lowercase extension, at most `maxFilenameBytes` UTF-8 bytes in total.
    func sanitizedFilenameWithExtension(_ rawName: String, defaultExtension: String) -> String {
        let pathExt = (rawName as NSString).pathExtension
        let ext = pathExt.isEmpty ? defaultExtension : pathExt
        let stemRaw = pathExt.isEmpty ? rawName : String(rawName.dropLast(pathExt.count + 1))
        let cleanExt = ext.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).lowercased()
        let suffix = cleanExt.isEmpty ? "" : ".\(cleanExt)"
        let marker = stemRaw.hasSuffix(" [弹幕版]") ? " [弹幕版]" : ""
        let clean = safeFilename(String(stemRaw.dropLast(marker.count)), maxLength: 100 - marker.count)
        let stem = Self.truncated(clean, maxUTF8Bytes: Self.maxFilenameBytes - (marker + suffix).utf8.count)
        return stem + marker + suffix
    }

    /// Cuts on a Character (grapheme) boundary so CJK and emoji are never split.
    public static func truncated(_ text: String, maxUTF8Bytes: Int) -> String {
        var out = ""
        var used = 0
        for ch in text {
            let n = String(ch).utf8.count
            if used + n > maxUTF8Bytes { break }
            out.append(ch)
            used += n
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespaces))
        return trimmed.isEmpty ? "video" : trimmed
    }

    private static func effectiveExtension(suggestedFilename: String, fallbackURL: URL) -> String {
        let fromSuggested = URL(fileURLWithPath: suggestedFilename).pathExtension.lowercased()
        if !fromSuggested.isEmpty { return fromSuggested }
        return fallbackURL.pathExtension.lowercased()
    }

    private static let fileMoveLock = NSLock()

    private static func copyToCategoryDir(sourceURL: URL, directory: URL, filename: String) throws -> URL {
        let staged = try stageCopy(sourceURL: sourceURL, directory: directory)
        defer { try? FileManager.default.removeItem(at: staged) }
        return try publish(staged, directory: directory, filename: filename)
    }

    private static func stageCopy(sourceURL: URL, directory: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".staging-\(UUID().uuidString).tmp")
        try fm.copyItem(at: sourceURL, to: staged)
        return staged
    }

    private static func publish(_ staged: URL, directory: URL, filename: String) throws -> URL {
        try fileMoveLock.withLock {
            let destination = uniqueURL(in: directory, filename: filename, fileManager: .default)
            try FileManager.default.moveItem(at: staged, to: destination)
            return destination
        }
    }

    static func uniqueURL(in directory: URL, filename: String, fileManager: FileManager) -> URL {
        let initial = directory.appendingPathComponent(filename, isDirectory: false)
        guard fileManager.fileExists(atPath: initial.path) else { return initial }

        let ext = initial.pathExtension
        let stem = initial.deletingPathExtension().lastPathComponent
        var counter = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let candidate = directory.appendingPathComponent(candidateName, isDirectory: false)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }
    }

    private static func fileSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attrs[.size] as? NSNumber else {
            return 0
        }
        return number.int64Value
    }
}
