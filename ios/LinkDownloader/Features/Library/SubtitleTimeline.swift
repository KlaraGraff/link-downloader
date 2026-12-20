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
        var cues: [SubtitleCue] = []
        var block: [String] = []
        func flush() {
            defer { block.removeAll(keepingCapacity: true) }
            guard let first = block.first, !first.hasPrefix("NOTE"),
                  let index = block.prefix(2).firstIndex(where: { $0.contains("-->") }),
                  let timing = block[index].wholeMatch(of: #/(\S+)\s+-->\s+(\S+)(?:\s+.*)?/#),
                  let start = seconds(timing.1), let end = seconds(timing.2), end > start else { return }
            let text = block.dropFirst(index + 1).joined(separator: "\n")
                .replacing(#/<[^>\n]+>/#, with: "")
                .replacing(#/&(#x[0-9a-fA-F]+|#[0-9]+|[a-z]+);/#) { match in
                    let name = match.1
                    if let value = entities[String(name)] { return value }
                    let hex = name.hasPrefix("#x")
                    if name.hasPrefix("#"), let code = UInt32(name.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
                       let scalar = Unicode.Scalar(code) { return String(scalar) }
                    return String(match.0)
                }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { cues.append(SubtitleCue(start: start, end: end, text: text)) }
        }
        for line in source.drop(while: { $0 == "\u{FEFF}" }).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { flush() } else { block.append(trimmed) }
        }
        flush()
        return cues.sorted { $0.start < $1.start }
    }

    private static let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
                                   "nbsp": "\u{a0}", "lrm": "\u{200e}", "rlm": "\u{200f}"]

    // Half-open intervals. Overlapping cues appear in start order, then file order.
    static func cue(at time: Double, in cues: [SubtitleCue]) -> String? {
        var active: [String] = []
        for cue in cues {
            if cue.start > time { break }
            if time < cue.end { active.append(cue.text) }
        }
        return active.isEmpty ? nil : active.joined(separator: "\n")
    }

    private static func seconds(_ value: Substring) -> Double? {
        guard let parts = value.wholeMatch(of: #/(?:([0-9]{2,}):)?([0-5][0-9]):([0-5][0-9])[.,]([0-9]{3})/#),
              let hours = Double(parts.1 ?? "0"), let minutes = Double(parts.2),
              let seconds = Double(parts.3), let milliseconds = Double(parts.4) else { return nil }
        let time = hours * 3600 + minutes * 60 + seconds + milliseconds / 1000
        return time.isFinite ? time : nil
    }
}

struct SubtitleTrack: Identifiable, Equatable {
    let url: URL
    let language: String
    // Unique within this video's directory and stable across sandbox relocations.
    var id: String { url.lastPathComponent }
    var label: String {
        switch language {
        case "zh-Hans": return String(localized: "Simplified Chinese")
        case "zh-Hant": return String(localized: "Traditional Chinese")
        default: break
        }
        switch language.split(separator: "-").first {
        case "zh": return String(localized: "Chinese")
        case "en": return String(localized: "English")
        case "ja": return String(localized: "Japanese")
        case "ko": return String(localized: "Korean")
        default: return Locale.current.localizedString(forIdentifier: language) ?? language
        }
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
            guard selection != oldValue else { return }
            text = nil
            defaults.set(selection, forKey: key)
        }
    }
    private var key = ""
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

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
        let saved = defaults.string(forKey: key)
        selection = found.first { $0.id == saved }?.id
    }

    func display(on player: AVPlayer) async {
        guard let track = tracks.first(where: { $0.id == selection }) else { return }
        let cues = await Task.detached(priority: .utility) {
            SubtitleTimeline.parse((try? Data(contentsOf: track.url)) ?? Data())
        }.value
        guard !Task.isCancelled, !cues.isEmpty else { return }
        let (updates, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10),
                                                   queue: .main) { _ in signal.yield(()) }
        let jump = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification,
            object: player.currentItem, queue: .main) { _ in signal.yield(()) }
        let status = player.observe(\.timeControlStatus) { _, _ in signal.yield(()) }
        let rate = player.observe(\.rate) { _, _ in signal.yield(()) }
        defer {
            status.invalidate()
            rate.invalidate()
            NotificationCenter.default.removeObserver(jump)
            player.removeTimeObserver(token)
        }
        signal.yield(())
        for await _ in updates {
            guard !Task.isCancelled, selection == track.id else { return }
            // A queued periodic sample may predate a paused seek. Always read the current playhead.
            let cue = SubtitleTimeline.cue(at: player.currentTime().seconds, in: cues)
            if text != cue { text = cue }
        }
    }
}
