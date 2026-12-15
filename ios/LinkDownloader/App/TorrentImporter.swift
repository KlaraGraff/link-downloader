import Foundation
import UniformTypeIdentifiers

enum TorrentImportError: LocalizedError, Equatable, Sendable {
    case notATorrentFile
    case emptyFile
    case fileTooLarge(maxBytes: Int64)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .notATorrentFile:
            return "请选择 .torrent 种子文件"
        case .emptyFile:
            return "种子文件为空"
        case .fileTooLarge(let maxBytes):
            let mb = maxBytes / (1024 * 1024)
            return "种子文件超过 \(mb) MB 上限"
        case .unreadable(let detail):
            return detail.isEmpty ? "无法读取这个种子文件" : "无法读取种子文件：\(detail)"
        }
    }
}

/// Copies user-picked or system-opened `.torrent` files into the app's caches directory off the main thread
/// so the Go `panEngine` can read them via its local-file torrent path detector (`pan/internal/share/detect.go`).
enum TorrentImporter {
    static let utiIdentifier = "org.bittorrent.torrent"
    static let maxFileSizeBytes: Int64 = 32 * 1024 * 1024
    static let cacheSubdirectoryName = "torrents"

    static var allowedContentTypes: [UTType] {
        var types: [UTType] = []
        if let byID = UTType(utiIdentifier) {
            types.append(byID)
        }
        if let byExt = UTType(filenameExtension: "torrent", conformingTo: .data),
           !types.contains(byExt) {
            types.append(byExt)
        }
        if types.isEmpty {
            types.append(.data)
        }
        return types
    }

    static func isTorrentFileURL(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "torrent"
    }

    static func sanitizedStem(for fileURL: URL) -> String {
        let rawStem = fileURL.deletingPathExtension().lastPathComponent
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"'<>|\r\n\t").union(.controlCharacters)
        let cleanedScalars = rawStem.unicodeScalars.map { forbidden.contains($0) ? " " : String($0) }.joined()
        let collapsed = cleanedScalars
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let truncated = String(collapsed.prefix(60)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return truncated.isEmpty ? "torrent" : truncated
    }

    /// Copies a `.torrent` file into `<cachesDirectory>/torrents/` off the main thread,
    /// handling security-scoped resource access cleanly.
    static func importTorrent(from sourceURL: URL, cachesDirectory: URL) async throws -> URL {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        return try await Task.detached(priority: .userInitiated) {
            defer {
                if accessed {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
            }
            return try Self.copyToCache(from: sourceURL, cachesDirectory: cachesDirectory)
        }.value
    }

    /// Synchronous copy helper (safe to call off the main thread or from unit tests).
    static func copyToCache(
        from sourceURL: URL,
        cachesDirectory: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        guard isTorrentFileURL(sourceURL) else {
            throw TorrentImportError.notATorrentFile
        }

        let targetDir = cachesDirectory.appendingPathComponent(cacheSubdirectoryName, isDirectory: true)
        try fileManager.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let destinationURL = targetDir.appendingPathComponent("\(sanitizedStem(for: sourceURL))-\(suffix).torrent")

        var coordinationError: NSError?
        var copyResult: Result<URL, Error> = .failure(TorrentImportError.unreadable("文件协调失败"))

        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordinationError) { readableURL in
            copyResult = Result {
                try Self.streamCopyValidatingSize(
                    from: readableURL,
                    to: destinationURL,
                    fileManager: fileManager
                )
                return destinationURL
            }
        }

        if let coordinationError {
            try? fileManager.removeItem(at: destinationURL)
            throw TorrentImportError.unreadable(coordinationError.localizedDescription)
        }

        do {
            return try copyResult.get()
        } catch {
            try? fileManager.removeItem(at: destinationURL)
            throw error
        }
    }

    private static func streamCopyValidatingSize(
        from sourceURL: URL,
        to destinationURL: URL,
        fileManager: FileManager
    ) throws {
        let values = try sourceURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        if values.isDirectory == true {
            throw TorrentImportError.notATorrentFile
        }
        if let declaredSize = values.fileSize {
            if declaredSize <= 0 {
                throw TorrentImportError.emptyFile
            }
            if Int64(declaredSize) > maxFileSizeBytes {
                throw TorrentImportError.fileTooLarge(maxBytes: maxFileSizeBytes)
            }
        }

        guard let input = InputStream(url: sourceURL) else {
            throw TorrentImportError.unreadable("无法打开文件流")
        }
        input.open()
        defer { input.close() }

        guard fileManager.createFile(atPath: destinationURL.path, contents: nil) else {
            throw TorrentImportError.unreadable("无法创建缓存文件")
        }
        let outputHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outputHandle.close() }

        let bufferSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        var totalBytes: Int64 = 0

        while true {
            let bytesRead = input.read(&buffer, maxLength: bufferSize)
            if bytesRead < 0 {
                throw TorrentImportError.unreadable(input.streamError?.localizedDescription ?? "读取失败")
            }
            if bytesRead == 0 {
                break
            }
            totalBytes += Int64(bytesRead)
            if totalBytes > maxFileSizeBytes {
                throw TorrentImportError.fileTooLarge(maxBytes: maxFileSizeBytes)
            }
            try outputHandle.write(contentsOf: buffer[0..<bytesRead])
        }

        if totalBytes == 0 {
            throw TorrentImportError.emptyFile
        }
    }
}
