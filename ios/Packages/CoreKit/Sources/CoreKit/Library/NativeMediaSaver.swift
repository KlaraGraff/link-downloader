import AVFoundation
import Foundation
#if canImport(Photos)
import Photos
#endif

/// Errors produced by `NativeMediaSaver`.
public enum MediaSaverError: Error, Sendable, Equatable, LocalizedError {
    case sourceFileMissing(String)
    case photoLibraryPermissionDenied
    case photoAssetCreationFailed(String)
    case emptyGallery

    public var errorDescription: String? {
        switch self {
        case .sourceFileMissing(let path):
            return "找不到待保存的媒体文件：\(path)"
        case .photoLibraryPermissionDenied:
            return "没有相册添加权限，请在系统设置中允许访问照片"
        case .photoAssetCreationFailed(let detail):
            return "保存到系统相册失败：\(detail)"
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

/// Default `PHPhotoLibrary` implementation requesting `.addOnly` authorization (PLAN.md §7 / §15.4).
public struct SystemPhotoLibraryBackend: PhotoLibraryBackend {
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

    private func performCreation(_ createPlaceholder: @escaping @Sendable () -> String?) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            var createdID: String?
            PHPhotoLibrary.shared().performChanges({
                createdID = createPlaceholder()
            }, completionHandler: { success, error in
                if let error {
                    continuation.resume(throwing: MediaSaverError.photoAssetCreationFailed(error.localizedDescription))
                } else if success, let id = createdID, !id.isEmpty {
                    continuation.resume(returning: id)
                } else {
                    continuation.resume(throwing: MediaSaverError.photoAssetCreationFailed("未能生成相册资源标识"))
                }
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
        try await Task.detached(priority: .utility) { [self] in
            let fm = FileManager.default
            guard fm.fileExists(atPath: fileURL.path) else {
                throw MediaSaverError.sourceFileMissing(fileURL.path)
            }
            let fileSize = Self.fileSize(at: fileURL)
            let ext = Self.effectiveExtension(suggestedFilename: suggestedFilename, fallbackURL: fileURL)
            let isImage = Self.imageExtensions.contains(ext)
            let isAudioOnly = Self.audioOnlyExtensions.contains(ext)

            let effectiveDestination: SaveDestination
            let downgradedToFiles: Bool
            if isAudioOnly {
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
                let savedURL = try Self.copyToCategoryDir(
                    sourceURL: fileURL,
                    directory: paths.documentsCategoryDir(.video),
                    filename: safeFile
                )
                let desc = downgradedToFiles
                    ? "「文件」App / 链接解析下载器/视频（当前设备相册不支持此编码，已改存文件）"
                    : "「文件」App / 链接解析下载器/视频"
                return SavedMediaResult(
                    primaryURI: savedURL.absoluteString,
                    secondaryFileURL: nil,
                    locationDescription: desc,
                    fileSizeBytes: fileSize
                )

            case .photos:
                let localID = isImage
                    ? try await photoLibrary.saveImage(at: fileURL, originalFilename: safeFile)
                    : try await photoLibrary.saveVideo(at: fileURL, originalFilename: safeFile)
                return SavedMediaResult(
                    primaryURI: "photos://\(localID)",
                    secondaryFileURL: nil,
                    locationDescription: "系统相册",
                    fileSizeBytes: fileSize
                )

            case .both:
                let localID = isImage
                    ? try await photoLibrary.saveImage(at: fileURL, originalFilename: safeFile)
                    : try await photoLibrary.saveVideo(at: fileURL, originalFilename: safeFile)
                let secondaryURL = try Self.copyToCategoryDir(
                    sourceURL: fileURL,
                    directory: paths.documentsCategoryDir(.video),
                    filename: safeFile
                )
                return SavedMediaResult(
                    primaryURI: "photos://\(localID)",
                    secondaryFileURL: secondaryURL,
                    locationDescription: "系统相册 与 「文件」App",
                    fileSizeBytes: fileSize
                )
            }
        }.value
    }

    public func saveGallery(
        files: [URL],
        livePhotoPairs: [LivePhotoPairPath],
        albumTitle: String?
    ) async throws -> SavedMediaResult {
        try await Task.detached(priority: .utility) { [photoLibrary, livePhotoSaver] in
            guard !files.isEmpty || !livePhotoPairs.isEmpty else {
                throw MediaSaverError.emptyGallery
            }

            var firstURI: String?
            var totalBytes: Int64 = 0

            for fileURL in files {
                guard FileManager.default.fileExists(atPath: fileURL.path) else {
                    throw MediaSaverError.sourceFileMissing(fileURL.path)
                }
                let ext = fileURL.pathExtension.lowercased()
                let localID: String
                if Self.imageExtensions.contains(ext) || ext.isEmpty {
                    localID = try await photoLibrary.saveImage(at: fileURL, originalFilename: nil)
                } else {
                    localID = try await photoLibrary.saveVideo(at: fileURL, originalFilename: nil)
                }
                if firstURI == nil {
                    firstURI = "photos://\(localID)"
                }
                totalBytes += Self.fileSize(at: fileURL)
            }

            for pair in livePhotoPairs {
                guard FileManager.default.fileExists(atPath: pair.photoURL.path) else {
                    throw MediaSaverError.sourceFileMissing(pair.photoURL.path)
                }
                let uri: String
                if let livePhotoSaver, FileManager.default.fileExists(atPath: pair.videoURL.path) {
                    uri = try await livePhotoSaver(pair)
                } else {
                    let localID = try await photoLibrary.saveImage(at: pair.photoURL, originalFilename: nil)
                    uri = "photos://\(localID)"
                }
                if firstURI == nil {
                    firstURI = uri
                }
                totalBytes += Self.fileSize(at: pair.photoURL)
                if FileManager.default.fileExists(atPath: pair.videoURL.path) {
                    totalBytes += Self.fileSize(at: pair.videoURL)
                }
            }

            let location: String
            if let albumTitle, !albumTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                location = "系统相册「\(albumTitle)」"
            } else {
                location = "系统相册"
            }
            return SavedMediaResult(
                primaryURI: firstURI ?? "photos://unknown",
                secondaryFileURL: nil,
                locationDescription: location,
                fileSizeBytes: totalBytes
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

        return await Task.detached(priority: .utility) {
            if let url = URL(string: savedURI), url.isFileURL {
                return FileManager.default.fileExists(atPath: url.path) ? .localFile(url) : .missing
            }
            if savedURI.hasPrefix("/") {
                let url = URL(fileURLWithPath: savedURI)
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
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        // Stage the copy to a hidden temp file in the destination directory first (parallel, no partial file visible),
        // then atomically claim a unique final name under lock via instant same-directory rename.
        let stagingURL = directory.appendingPathComponent(".staging-\(UUID().uuidString).tmp", isDirectory: false)
        try fm.copyItem(at: sourceURL, to: stagingURL)
        do {
            return try fileMoveLock.withLock {
                let destination = uniqueURL(in: directory, filename: filename, fileManager: fm)
                try fm.moveItem(at: stagingURL, to: destination)
                return destination
            }
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw error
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
