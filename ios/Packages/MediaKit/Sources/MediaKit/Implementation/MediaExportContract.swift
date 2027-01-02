@preconcurrency import AVFoundation
import Foundation

/// Check the bytes and presentation timeline, independent of the filename.
public struct MediaExportContract: Sendable {
    public let duration: Double
    public let video: Bool
    public let audio: Bool

    public init(duration: Double, video: Bool, audio: Bool) {
        self.duration = duration
        self.video = video
        self.audio = audio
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
        guard duration.isFinite, duration > 0, actual > 0, abs(actual - duration) <= tolerance,
              videos.count == (video ? 1 : 0), audios.count == (audio ? 1 : 0),
              video ? ["ftypmp42", "ftypmp41", "ftypisom"].contains(brand) : brand == "ftypM4A ",
              try await asset.load(.isPlayable) else {
            throw MediaKitError.writerFailed("导出文件的时长、轨道或封装格式不符合要求")
        }
        for track in videos + audios {
            let span = try await track.load(.timeRange)
            guard abs(span.start.seconds) <= tolerance, abs(span.duration.seconds - duration) <= tolerance else {
                throw MediaKitError.writerFailed("导出轨道时长不符合要求")
            }
        }
    }
}
