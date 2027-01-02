@preconcurrency import AVFoundation
import Foundation

/// Check the bytes and presentation timeline, independent of the filename.
public struct MediaExportContract: Sendable {
    public let duration: Double
    public let video: Bool
    public let audio: Bool
    /// Where a track of the source ends before the requested duration. Nil means that it lasts to the end.
    public let videoEnd: Double?
    public let audioEnd: Double?

    public init(duration: Double, video: Bool, audio: Bool, videoEnd: Double? = nil, audioEnd: Double? = nil) {
        self.duration = duration
        self.video = video
        self.audio = audio
        self.videoEnd = videoEnd
        self.audioEnd = audioEnd
    }

    /// The end of each track of an export that was already checked, for a later check of the same file.
    public static func trackEnds(of url: URL) async throws -> (video: Double?, audio: Double?) {
        let asset = AVURLAsset(url: url)
        let video = try await asset.loadTracks(withMediaType: .video).first?.load(.timeRange).end.seconds
        let audio = try await asset.loadTracks(withMediaType: .audio).first?.load(.timeRange).end.seconds
        return (video, audio)
    }

    public func verify(_ url: URL) async throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let header = try file.read(upToCount: 12) ?? Data()
        let brand = String(decoding: header.dropFirst(4), as: UTF8.self)
        let asset = AVURLAsset(url: url)
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        let actual = try await asset.load(.duration).seconds
        // Allow rounding to adjacent video frames and AAC packets.
        let tolerance = min(0.12, duration * 0.1)
        let ends = (video ? [videoEnd ?? duration] : []) + (audio ? [audioEnd ?? duration] : [])
        guard duration.isFinite, duration > 0, actual > 0,
              actual >= (ends.max() ?? duration) - tolerance, actual <= duration + tolerance,
              videos.count == (video ? 1 : 0), audios.count == (audio ? 1 : 0),
              video ? ["ftypmp42", "ftypmp41", "ftypisom"].contains(brand) : brand == "ftypM4A ",
              try await asset.load(.isPlayable) else {
            throw MediaKitError.writerFailed("导出文件的时长、轨道或封装格式不符合要求")
        }
        for (track, end) in zip(videos + audios, ends) {
            let span = try await track.load(.timeRange)
            guard abs(span.start.seconds) <= tolerance,
                  span.duration.seconds >= end - tolerance, span.duration.seconds <= duration + tolerance else {
                throw MediaKitError.writerFailed("导出轨道时长不符合要求")
            }
        }
    }
}
