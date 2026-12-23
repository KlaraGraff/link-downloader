import CoreKit
import Foundation
import Photos
import UniformTypeIdentifiers

enum PhotoExportError: LocalizedError {
    case noAccess
    case notFound(limitedAccess: Bool)

    var errorDescription: String? {
        switch self {
        case .noAccess:
            return "没有读取相册的权限，请在系统设置里允许访问「照片」"
        case .notFound(limitedAccess: true):
            return "相册里看不到它：可能已删除，或不在你允许访问的照片里"
        case .notFound(limitedAccess: false):
            return "相册里找不到它，可能已被删除"
        }
    }
}

/// Copies the original of one Photos item to a temporary file. It can be cancelled, also while iCloud is loading it.
/// Not bound to an actor, so the Photos lookups stay off the main thread.
enum PhotoExport {
    static func run(
        localIdentifier: String,
        baseName: String,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> PreparedMediaExport {
        var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if access == .notDetermined {
            access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard access == .authorized || access == .limited else { throw PhotoExportError.noAccess }
        try Task.checkCancellation()

        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject else {
            throw PhotoExportError.notFound(limitedAccess: access == .limited)
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: { $0.type == .video || $0.type == .fullSizeVideo })
            ?? resources.first(where: { $0.type == .photo || $0.type == .fullSizePhoto })
            ?? resources.first else {
            throw CocoaError(.fileReadUnknown)
        }
        let type = UTType(resource.uniformTypeIdentifier) ?? .data
        let ext = type.preferredFilenameExtension ?? (asset.mediaType == .video ? "mp4" : "jpg")
        let filename = Self.filename(baseName, extension: ext)
        removeOldCopies()
        // Its own folder, so the shared file can carry the real title.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(filename)
        do {
            try await copy(resource, to: file, onProgress: onProgress)
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return PreparedMediaExport(fileURL: file, suggestedFilename: filename, contentType: type,
                                   shouldDeleteTempFileOnCompletion: true)
    }

    /// The title, cut to what the file system takes: 80 characters with emoji can be more than 255 bytes.
    static func filename(_ baseName: String, extension ext: String) -> String {
        let suffix = ".\(ext)"
        let stem = baseName.hasSuffix(suffix) ? String(baseName.dropLast(suffix.count)) : baseName
        return NativeMediaSaver.truncated(stem, maxUTF8Bytes: 200) + suffix
    }

    /// Copies left behind when the app was closed or an export was cancelled in the system's page.
    private static func removeOldCopies() {
        let files = FileManager.default
        let old = (try? files.contentsOfDirectory(at: files.temporaryDirectory,
                                                  includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for url in old where url.lastPathComponent.hasPrefix("export-") {
            let changed = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let changed, changed < Date(timeIntervalSinceNow: -86_400) { try? files.removeItem(at: url) }
        }
    }

    private static func copy(
        _ resource: PHAssetResource,
        to file: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Data().write(to: file)
        let copier = Copier(try FileHandle(forWritingTo: file))
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = onProgress
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard copier.begin(continuation) else { return }
                let id = PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
                    copier.write(data)
                } completionHandler: { error in
                    copier.finish(error)
                }
                copier.started(id)
            }
        } onCancel: {
            copier.finish(CancellationError())
        }
    }

    /// Ends exactly once: when Photos is done, a write fails, or the user cancels.
    private final class Copier: @unchecked Sendable {
        private let lock = NSLock()
        private let handle: FileHandle
        private var continuation: CheckedContinuation<Void, Error>?
        private var request: PHAssetResourceDataRequestID?
        private var ended = false

        init(_ handle: FileHandle) { self.handle = handle }

        func begin(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
            lock.lock()
            if !ended { self.continuation = continuation }
            let proceed = !ended
            lock.unlock()
            if !proceed { continuation.resume(throwing: CancellationError()) }
            return proceed
        }

        func started(_ id: PHAssetResourceDataRequestID) {
            lock.lock()
            request = id
            let late = ended
            lock.unlock()
            if late { PHAssetResourceManager.default().cancelDataRequest(id) }
        }

        func write(_ data: Data) {
            lock.lock()
            var failure: Error?
            if !ended {
                do { try handle.write(contentsOf: data) } catch { failure = error }
            }
            lock.unlock()
            if let failure { finish(failure) }
        }

        func finish(_ error: Error?) {
            lock.lock()
            guard !ended else { return lock.unlock() }
            ended = true
            let waiting = continuation
            let id = request
            continuation = nil
            var result = error
            do { try handle.close() } catch let closing { result = result ?? closing }
            lock.unlock()
            if result != nil, let id { PHAssetResourceManager.default().cancelDataRequest(id) }
            if let result { waiting?.resume(throwing: result) } else { waiting?.resume() }
        }
    }
}
