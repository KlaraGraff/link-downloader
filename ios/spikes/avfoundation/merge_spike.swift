// AVFoundation capability spike: which downloaded stream types open, and which video+audio pairs
// merge into MP4 without re-encoding (AVAssetReader/AVAssetWriter passthrough).
// macOS:  xcrun swiftc -O -o merge_spike merge_spike.swift && ./merge_spike <dir>
// iOS simulator: xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator -O -o merge_spike_sim merge_spike.swift
//                xcrun simctl spawn <device> $PWD/merge_spike_sim <dir>
import AVFoundation
import Foundation

setvbuf(stdout, nil, _IONBF, 0)
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
func u(_ n: String) -> URL { dir.appendingPathComponent(n) }

func fourcc(_ t: AVAssetTrack) async -> String {
    guard let descs = try? await t.load(.formatDescriptions), let d = descs.first else { return "?" }
    let c = CMFormatDescriptionGetMediaSubType(d)
    let s = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((c >> $0) & 0xff))) }
    return String(s)
}

func probe(_ name: String) async {
    let a = AVURLAsset(url: u(name))
    do {
        let tracks = try await a.load(.tracks)
        var parts: [String] = []
        for t in tracks { parts.append("\(t.mediaType.rawValue):\(await fourcc(t))") }
        let playable = (try? await a.load(.isPlayable)) ?? false
        print("OPEN  \(name): \(parts.joined(separator: ",")) playable=\(playable)")
    } catch {
        print("FAIL  \(name): \(error.localizedDescription)")
    }
}

// Merge via AVAssetReader/AVAssetWriter passthrough (no re-encode).
func mergeRW(_ v: String, _ a: String?, out: String) async {
    let dst = u(out); try? FileManager.default.removeItem(at: dst)
    do {
        let writer = try AVAssetWriter(outputURL: dst, fileType: .mp4)
        var pairs: [(AVAssetReader, AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for (name, type) in [(v, AVMediaType.video), (a, AVMediaType.audio)] {
            guard let name else { continue }
            let asset = AVURLAsset(url: u(name))
            guard let track = try await asset.loadTracks(withMediaType: type).first else { throw NSError(domain: "no \(type.rawValue) track", code: 1) }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            reader.add(output)
            let hint = try await track.load(.formatDescriptions).first
            let input = AVAssetWriterInput(mediaType: type, outputSettings: nil, sourceFormatHint: hint)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw NSError(domain: "writer cannot add \(type.rawValue) input", code: 2) }
            writer.add(input)
            pairs.append((reader, output, input))
        }
        guard writer.startWriting() else { throw writer.error ?? NSError(domain: "startWriting", code: 3) }
        writer.startSession(atSourceTime: .zero)
        for (reader, _, _) in pairs { reader.startReading() }
        // Feed all inputs concurrently: the writer interleaves tracks and blocks one input until the other catches up.
        let group = DispatchGroup()
        for (i, (reader, output, input)) in pairs.enumerated() {
            group.enter()
            let q = DispatchQueue(label: "mux.\(i)")
            var finished = false
            input.requestMediaDataWhenReady(on: q) {
                while input.isReadyForMoreMediaData && !finished {
                    if let buf = output.copyNextSampleBuffer() {
                        if !input.append(buf) { finished = true; input.markAsFinished(); group.leave(); return }
                    } else {
                        finished = true
                        _ = reader.status
                        input.markAsFinished(); group.leave(); return
                    }
                }
            }
        }
        await withCheckedContinuation { c in group.notify(queue: .global()) { c.resume() } }
        for (reader, _, _) in pairs where reader.status == .failed { throw reader.error ?? NSError(domain: "read", code: 5) }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? NSError(domain: "finish", code: 6) }
        let size = (try? FileManager.default.attributesOfItem(atPath: dst.path)[.size] as? Int) ?? 0
        print("MERGE OK   \(v) + \(a ?? "-") -> \(out) (\(size) bytes)")
    } catch {
        print("MERGE FAIL \(v) + \(a ?? "-") -> \(out): \(error)")
    }
}

// Merge via AVMutableComposition + AVAssetExportSession passthrough.
func mergeExport(_ v: String, _ a: String, out: String) async {
    let dst = u(out); try? FileManager.default.removeItem(at: dst)
    do {
        let comp = AVMutableComposition()
        for (name, type) in [(v, AVMediaType.video), (a, AVMediaType.audio)] {
            let asset = AVURLAsset(url: u(name))
            guard let t = try await asset.loadTracks(withMediaType: type).first else { throw NSError(domain: "no track", code: 1) }
            let dur = try await asset.load(.duration)
            let ct = comp.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)!
            try ct.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: t, at: .zero)
        }
        guard let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else { throw NSError(domain: "no export session", code: 2) }
        try await ex.export(to: dst, as: .mp4)
        print("EXPORT OK   \(v) + \(a) -> \(out)")
    } catch {
        print("EXPORT FAIL \(v) + \(a) -> \(out): \(error)")
    }
}


let types = AVURLAsset.audiovisualTypes().map(\.rawValue).filter { $0.contains("mpeg-2") || $0.contains("transport") || $0.contains("webm") || $0.contains("matroska") }
print("audiovisualTypes (filtered): \(types)")
for f in ["v_h264.mp4", "v_hevc.mp4", "v_av1.mp4", "v_vp9.mp4", "v_vp9.webm", "a_aac.m4a", "a_opus.mp4", "a_opus.webm", "av_h264_aac.ts", "v_h264_frag.mp4", "a_aac_frag.m4a"] {
    await probe(f)
}
await mergeRW("v_h264.mp4", "a_aac.m4a", out: "m_h264_aac.mp4")
await mergeRW("v_hevc.mp4", "a_aac.m4a", out: "m_hevc_aac.mp4")
await mergeRW("v_av1.mp4", "a_aac.m4a", out: "m_av1_aac.mp4")
await mergeRW("v_vp9.mp4", "a_opus.mp4", out: "m_vp9_opus.mp4")
await mergeRW("v_h264_frag.mp4", "a_aac_frag.m4a", out: "m_frag.mp4")
await mergeRW("av_h264_aac.ts", "av_h264_aac.ts", out: "m_ts_both.mp4")
await mergeExport("v_h264.mp4", "a_aac.m4a", out: "e_h264_aac.mp4")
