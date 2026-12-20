import AVFoundation
import Photos
import Observation
import Foundation

struct SubtitleCue: Equatable {
    let start: Double
    let end: Double
    let text: String
}

enum SubtitleTimeline {
    static func parse(_ data: Data) -> [SubtitleCue] {
        guard let source = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else { return [] }
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return normalized.components(separatedBy: "\n\n").compactMap { block in
            let lines = block.split(separator: "\n").map(String.init)
            guard let index = lines.firstIndex(where: { $0.contains(" --> ") }) else { return nil }
            let times = lines[index].components(separatedBy: " --> ")
            guard times.count == 2, let start = seconds(times[0]),
                  let end = seconds(times[1].components(separatedBy: " ").first ?? ""), end > start else { return nil }
            let text = lines.dropFirst(index + 1).joined(separator: "\n")
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : SubtitleCue(start: start, end: end, text: text)
        }.sorted { $0.start < $1.start }
    }

    static func cue(at time: Double, in cues: [SubtitleCue]) -> String? {
        cues.first { time >= $0.start && time < $0.end }?.text
    }

    private static func seconds(_ value: String) -> Double? {
        let normalized = value.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return nil }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }
}

struct SubtitleTrack: Identifiable, Equatable {
    let url: URL
    let language: String
    var id: String { url.lastPathComponent }
    var label: String { Self.name(language) }
    private static func name(_ code: String) -> String {
        let names = ["zh": "中文", "zh-Hans": "简体中文", "zh-Hant": "繁体中文", "en": "English", "ja": "日本語", "ko": "한국어"]
        return names[code] ?? names[code.components(separatedBy: "-").first ?? ""] ?? code
    }

    static func find(directory: URL, baseName: String) -> [SubtitleTrack] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        let stem = baseName.replacingOccurrences(of: #" \(\d+\)$"#, with: "", options: .regularExpression)
        return files.compactMap { file in
            let name = file.lastPathComponent
            guard name.hasPrefix(stem + "."), ["srt", "vtt"].contains(file.pathExtension.lowercased()) else { return nil }
            let code = String(name.dropFirst(stem.count + 1).dropLast(file.pathExtension.count + 1))
            return code.isEmpty ? nil : SubtitleTrack(url: file, language: code)
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }
}

@MainActor @Observable
final class SubtitleControls {
    var tracks: [SubtitleTrack] = []
    var text: String?
    var selection: String? {
        didSet {
            text = nil
            UserDefaults.standard.set(selection, forKey: key)
        }
    }
    private var key = ""

    func discover(_ target: MediaPlayerTarget, directory: URL) async {
        let isolated = LinkDownloaderApp.isUITestIsolated
        let found = await Task.detached(priority: .utility) { () -> [SubtitleTrack] in
            switch target.source {
            case .localFile(let url):
                return SubtitleTrack.find(directory: isolated ? url.deletingLastPathComponent() : directory,
                                          baseName: url.deletingPathExtension().lastPathComponent)
            case .photoLibrary(let id):
                guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
                      let file = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video })
                else { return [] }
                return SubtitleTrack.find(directory: directory,
                                          baseName: (file.originalFilename as NSString).deletingPathExtension)
            }
        }.value
        guard !Task.isCancelled else { return }
        key = "player.subtitle.\(target.positionKey)"
        tracks = found
        if let saved = UserDefaults.standard.string(forKey: key), found.contains(where: { $0.id == saved }) {
            selection = saved
        }
    }

    func display(on player: AVPlayer) async {
        guard let track = tracks.first(where: { $0.id == selection }) else { return }
        let cues = await Task.detached(priority: .utility) {
            SubtitleTimeline.parse((try? Data(contentsOf: track.url)) ?? Data())
        }.value
        guard !Task.isCancelled, !cues.isEmpty else { return }
        let (times, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield(player.currentTime().seconds)
        let token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10),
                                                   queue: .main) { time in
            continuation.yield(time.seconds)
        }
        defer { player.removeTimeObserver(token) }
        for await time in times {
            guard !Task.isCancelled, selection == track.id else { return }
            let cue = SubtitleTimeline.cue(at: time, in: cues)
            if text != cue { text = cue }
        }
    }
}
