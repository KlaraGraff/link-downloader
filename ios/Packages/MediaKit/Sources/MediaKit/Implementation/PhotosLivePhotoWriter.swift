@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import os
import Photos
import UniformTypeIdentifiers

/// Prepared Live Photo files whose still image and paired QuickTime video carry matching
/// content-identifier metadata and a `still-image-time` timed metadata track.
public struct PreparedLivePhotoPair: Sendable, Equatable {
    public let photoURL: URL
    public let pairedVideoURL: URL
    public let assetIdentifier: String

    public init(photoURL: URL, pairedVideoURL: URL, assetIdentifier: String) {
        self.photoURL = photoURL
        self.pairedVideoURL = pairedVideoURL
        self.assetIdentifier = assetIdentifier
    }
}

/// Injectable commit seam so unit tests can verify metadata injection & pairing without
/// triggering iOS Photos permission alerts.
public protocol LivePhotoCommitter: Sendable {
    func commit(_ prepared: PreparedLivePhotoPair) async throws -> String
}

/// Production Photos library committer using `.addOnly` authorization and `PHAssetCreationRequest`.
public struct SystemPhotosLivePhotoCommitter: LivePhotoCommitter, Sendable {
    public init() {}

    public func commit(_ prepared: PreparedLivePhotoPair) async throws -> String {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw MediaKitError.livePhotoFailed("没有相册添加权限（status=\(status.rawValue)）")
        }

        final class IdentifierBox: @unchecked Sendable {
            var localIdentifier: String?
        }
        let box = IdentifierBox()

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let photoOptions = PHAssetResourceCreationOptions()
                photoOptions.shouldMoveFile = false
                request.addResource(with: .photo, fileURL: prepared.photoURL, options: photoOptions)

                let videoOptions = PHAssetResourceCreationOptions()
                videoOptions.shouldMoveFile = false
                request.addResource(with: .pairedVideo, fileURL: prepared.pairedVideoURL, options: videoOptions)

                box.localIdentifier = request.placeholderForCreatedAsset?.localIdentifier
            }
        } catch {
            throw MediaKitError.livePhotoFailed(error.localizedDescription)
        }

        guard let localID = box.localIdentifier, !localID.isEmpty else {
            throw MediaKitError.livePhotoFailed("系统相册未返回资产标识")
        }
        return "photos://\(localID)"
    }
}

/// Native iOS Live Photo writer replacing Android Motion Photo.
///
/// Injects matching `assetIdentifier` metadata into:
/// - Still image: `kCGImagePropertyMakerAppleDictionary["17"]` via `CGImageDestination`
/// - Paired video (`.mov`): QuickTime `com.apple.quicktime.content.identifier` + `com.apple.quicktime.still-image-time`
///   timed metadata track via `AVAssetWriter` passthrough
/// Then commits the pair via `LivePhotoCommitter` (`PHAssetCreationRequest` in production).
public struct PhotosLivePhotoWriter: LivePhotoWriter, Sendable {
    public static let makerAppleAssetIdentifierKey = "17"
    /// ImageIO enforces a 36-byte maximum length for `{MakerApple}` tag-17 (standard UUID string).
    public static let maxMakerAppleIdentifierLength = 36
    public static let stillImageTimeMetadataIdentifier = "mdta/com.apple.quicktime.still-image-time"
    public static let stillImageTimeKey = "com.apple.quicktime.still-image-time"

    private let committer: any LivePhotoCommitter

    public init(committer: any LivePhotoCommitter = SystemPhotosLivePhotoCommitter()) {
        self.committer = committer
    }

    public func saveLivePhoto(_ pair: LivePhotoPair) async throws -> String {
        try await runUtilityTask {
            try Task.checkCancellationOrThrowMediaCancelled()

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("mediakit-livephoto-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let prepared = try await prepareLivePhoto(pair, in: tempDir)
            try Task.checkCancellationOrThrowMediaCancelled()
            return try await committer.commit(prepared)
        }
    }

    /// Generates metadata-tagged still image and paired `.mov` inside `directory`.
    public func prepareLivePhoto(_ pair: LivePhotoPair, in directory: URL) async throws -> PreparedLivePhotoPair {
        try await runUtilityTask {
            try Task.checkCancellationOrThrowMediaCancelled()

            let rawIdentifier = pair.assetIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawIdentifier.isEmpty else {
                throw MediaKitError.livePhotoFailed("实况照片配对标识不能为空")
            }
            let identifier = Self.normalizedAssetIdentifier(rawIdentifier)

            let fm = FileManager.default
            guard fm.fileExists(atPath: pair.photoURL.path) else {
                throw MediaKitError.unreadableInput("实况照片静图不存在：\(pair.photoURL.lastPathComponent)")
            }
            guard fm.fileExists(atPath: pair.pairedVideoURL.path) else {
                throw MediaKitError.unreadableInput("实况照片配对视频不存在：\(pair.pairedVideoURL.lastPathComponent)")
            }

            if !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            }

            let taggedPhotoURL = try writeTaggedPhoto(
                from: pair.photoURL,
                assetIdentifier: identifier,
                in: directory
            )
            try Task.checkCancellationOrThrowMediaCancelled()

            let taggedVideoURL = directory.appendingPathComponent("live_paired.mov")
            try await writeTaggedPairedVideo(
                from: pair.pairedVideoURL,
                to: taggedVideoURL,
                assetIdentifier: identifier
            )

            return PreparedLivePhotoPair(
                photoURL: taggedPhotoURL,
                pairedVideoURL: taggedVideoURL,
                assetIdentifier: identifier
            )
        }
    }

    // MARK: - Metadata Inspection Helpers (useful for verification & tests)

    /// Ensures the pairing identifier fits within ImageIO's 36-byte `{MakerApple}` tag-17 limit
    /// so the still photo and paired QuickTime movie always carry the exact same identifier.
    public static func normalizedAssetIdentifier(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.utf8.count <= maxMakerAppleIdentifierLength {
            return trimmed
        }
        return String(trimmed.utf8.prefix(maxMakerAppleIdentifierLength).map { Character(UnicodeScalar($0)) })
    }

    public static func readPhotoAssetIdentifier(from photoURL: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(photoURL as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let makerApple = props[kCGImagePropertyMakerAppleDictionary] as? [String: Any] else {
            return nil
        }
        return makerApple[makerAppleAssetIdentifierKey] as? String
    }

    public static func readVideoContentIdentifier(from videoURL: URL) async -> String? {
        let asset = AVURLAsset(url: videoURL)
        guard let metadata = try? await asset.load(.metadata) else {
            return nil
        }
        for item in metadata {
            if item.keySpace == .quickTimeMetadata,
               let key = item.key as? String,
               key == AVMetadataKey.quickTimeMetadataKeyContentIdentifier.rawValue {
                return try? await item.load(.stringValue)
            }
        }
        return nil
    }

    // MARK: - Still Image Metadata Injection

    private func writeTaggedPhoto(from sourceURL: URL, assetIdentifier: String, in directory: URL) throws -> URL {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else {
            throw MediaKitError.unreadableInput("无法读取静图文件：\(sourceURL.lastPathComponent)")
        }

        let sourceUTI = CGImageSourceGetType(source) as String?
        let isHEIC = sourceUTI == UTType.heic.identifier
        let isJPEG = sourceUTI == UTType.jpeg.identifier

        let targetUTI: CFString
        let ext: String
        if isHEIC {
            targetUTI = UTType.heic.identifier as CFString
            ext = "heic"
        } else {
            targetUTI = UTType.jpeg.identifier as CFString
            ext = "jpg"
        }

        let destinationURL = directory.appendingPathComponent("live_photo.\(ext)")
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }

        guard let destination = CGImageDestinationCreateWithURL(destinationURL as CFURL, targetUTI, 1, nil) else {
            throw MediaKitError.livePhotoFailed("无法创建静图写入目标")
        }

        var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        var makerApple = (properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any]) ?? [:]
        makerApple[Self.makerAppleAssetIdentifierKey] = assetIdentifier
        properties[kCGImagePropertyMakerAppleDictionary] = makerApple

        if isJPEG || isHEIC {
            CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
        } else {
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw MediaKitError.unreadableInput("无法解码静图图像数据")
            }
            CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        }

        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: destinationURL)
            throw MediaKitError.livePhotoFailed("静图写入 Live Photo 配对元数据失败")
        }

        return destinationURL
    }

    // MARK: - Paired Video Metadata Injection

    private func writeTaggedPairedVideo(from sourceURL: URL, to destinationURL: URL, assetIdentifier: String) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw MediaKitError.missingTrack("video")
        }
        let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: destinationURL, fileType: .mov)
        } catch {
            throw MediaKitError.livePhotoFailed("无法创建配对视频写入器：\(error.localizedDescription)")
        }

        let contentIDItem = AVMutableMetadataItem()
        contentIDItem.keySpace = .quickTimeMetadata
        contentIDItem.key = AVMetadataKey.quickTimeMetadataKeyContentIdentifier as NSString
        contentIDItem.dataType = kCMMetadataBaseDataType_UTF8 as String
        contentIDItem.value = assetIdentifier as NSString
        writer.metadata = [contentIDItem]

        struct TrackSpec {
            let track: AVAssetTrack
            let mediaType: AVMediaType
        }
        var specs: [TrackSpec] = [TrackSpec(track: videoTrack, mediaType: .video)]
        if let audioTrack {
            specs.append(TrackSpec(track: audioTrack, mediaType: .audio))
        }

        struct TrackPipe: @unchecked Sendable {
            let reader: AVAssetReader
            let output: AVAssetReaderTrackOutput
            let input: AVAssetWriterInput
            let queue: DispatchQueue
        }
        var pipes: [TrackPipe] = []

        do {
            for (idx, spec) in specs.enumerated() {
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: spec.track, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw MediaKitError.unreadableInput("无法读取配对视频 \(spec.mediaType.rawValue) 轨道")
                }
                reader.add(output)

                let hint = try await spec.track.load(.formatDescriptions).first
                let input = AVAssetWriterInput(mediaType: spec.mediaType, outputSettings: nil, sourceFormatHint: hint)
                input.expectsMediaDataInRealTime = false
                if spec.mediaType == .video {
                    input.transform = (try? await spec.track.load(.preferredTransform)) ?? .identity
                }
                guard writer.canAdd(input) else {
                    throw MediaKitError.unsupportedFormat("无法写入配对视频 \(spec.mediaType.rawValue) 轨道")
                }
                writer.add(input)

                let queue = DispatchQueue(
                    label: "com.linkdownloader.mediakit.livephoto.\(spec.mediaType.rawValue).\(idx).\(UUID().uuidString)",
                    qos: .utility
                )
                pipes.append(TrackPipe(reader: reader, output: output, input: input, queue: queue))
            }

            // Add QuickTime `still-image-time` timed metadata track required by Photos.app.
            let metadataAdaptor = try Self.makeStillImageTimeMetadataAdaptor(for: writer)

            guard writer.startWriting() else {
                throw MediaKitError.livePhotoFailed(writer.error?.localizedDescription ?? "配对视频写入启动失败")
            }
            writer.startSession(atSourceTime: .zero)

            // Emit still-image-time = 0 at start of video.
            let stillTimeItem = AVMutableMetadataItem()
            stillTimeItem.keySpace = .quickTimeMetadata
            stillTimeItem.key = Self.stillImageTimeKey as NSString
            stillTimeItem.dataType = kCMMetadataBaseDataType_SInt8 as String
            stillTimeItem.value = NSNumber(value: Int8(0))
            let metadataGroup = AVTimedMetadataGroup(
                items: [stillTimeItem],
                timeRange: CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 600))
            )
            if metadataAdaptor.assetWriterInput.isReadyForMoreMediaData {
                metadataAdaptor.append(metadataGroup)
            }
            metadataAdaptor.assetWriterInput.markAsFinished()

            for pipe in pipes {
                guard pipe.reader.startReading() else {
                    throw MediaKitError.unreadableInput(pipe.reader.error?.localizedDescription ?? "读取配对视频失败")
                }
            }

            final class PumpState: @unchecked Sendable {
                private let lock = OSAllocatedUnfairLock(initialState: (cancelled: false, error: Error?.none))
                var isCancelled: Bool { lock.withLock { $0.cancelled } }
                var firstError: Error? { lock.withLock { $0.error } }
                func markCancelled() { lock.withLock { $0.cancelled = true } }
                func record(_ err: Error) {
                    lock.withLock { state in
                        if state.error == nil { state.error = err }
                    }
                }
            }

            let state = PumpState()
            let group = DispatchGroup()
            var cancelHooks: [@Sendable () -> Void] = []

            for pipe in pipes {
                group.enter()
                final class DoneFlag: @unchecked Sendable { var finished = false }
                let doneFlag = DoneFlag()

                let finish: @Sendable () -> Void = {
                    guard !doneFlag.finished else { return }
                    doneFlag.finished = true
                    if state.isCancelled || state.firstError != nil {
                        pipe.reader.cancelReading()
                    }
                    pipe.input.markAsFinished()
                    group.leave()
                }
                cancelHooks.append {
                    pipe.queue.async(execute: finish)
                }

                pipe.input.requestMediaDataWhenReady(on: pipe.queue) {
                    while pipe.input.isReadyForMoreMediaData && !doneFlag.finished {
                        if state.isCancelled {
                            finish()
                            return
                        }
                        if let sample = pipe.output.copyNextSampleBuffer() {
                            if !pipe.input.append(sample) {
                                state.record(MediaKitError.livePhotoFailed("写入配对视频样本失败"))
                                finish()
                                return
                            }
                        } else {
                            if pipe.reader.status == .failed {
                                state.record(pipe.reader.error ?? MediaKitError.unreadableInput("读取配对视频样本失败"))
                            }
                            finish()
                            return
                        }
                    }
                }
            }

            let hooks = cancelHooks
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    group.notify(queue: DispatchQueue.global(qos: .utility)) {
                        continuation.resume()
                    }
                }
            } onCancel: {
                state.markCancelled()
                for hook in hooks { hook() }
            }

            if state.isCancelled || Task.isCancelled {
                throw MediaKitError.cancelled
            }
            if let err = state.firstError {
                if let writerError = writer.error {
                    throw MediaKitError.livePhotoFailed(writerError.localizedDescription)
                }
                throw err
            }

            await writer.finishWriting()
            guard writer.status == .completed else {
                throw MediaKitError.livePhotoFailed(writer.error?.localizedDescription ?? "配对视频封装未完成")
            }
        } catch {
            for pipe in pipes where pipe.reader.status == .reading {
                pipe.reader.cancelReading()
            }
            if writer.status == .writing {
                writer.cancelWriting()
            }
            try? FileManager.default.removeItem(at: destinationURL)
            if error is CancellationError {
                throw MediaKitError.cancelled
            }
            throw error
        }
    }

    private static func makeStillImageTimeMetadataAdaptor(
        for writer: AVAssetWriter
    ) throws -> AVAssetWriterInputMetadataAdaptor {
        let specification: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: stillImageTimeMetadataIdentifier,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_SInt8 as String
        ]
        var formatDescription: CMFormatDescription?
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [specification] as CFArray,
            formatDescriptionOut: &formatDescription
        )
        guard status == noErr, let formatDescription else {
            throw MediaKitError.livePhotoFailed("无法创建 still-image-time 元数据格式描述（OSStatus=\(status)）")
        }

        let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: formatDescription)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw MediaKitError.livePhotoFailed("AVAssetWriter 不支持添加实况照片元数据轨")
        }
        writer.add(input)
        return AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
    }
}
