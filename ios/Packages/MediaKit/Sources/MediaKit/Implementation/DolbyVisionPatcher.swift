import Foundation

/// MP4 box-level Dolby Vision configuration (`dvcC` / `dvvC` / `dvwC`) inspector and patcher.
///
/// Mirrors the Android `DolbyVision.kt` strategy: if `AVAssetWriter` strips the Dolby Vision
/// configuration box during passthrough muxing, `restore(_:into:)` appends a patched `moov`
/// atom to EOF and marks the original `moov` atom as `free`, preserving all `mdat` chunk offsets.
public struct DolbyVisionConfiguration: Sendable, Equatable {
    public let entryType: String
    public let boxType: String
    public let boxData: Data

    public init(entryType: String, boxType: String, boxData: Data) {
        self.entryType = entryType
        self.boxType = boxType
        self.boxData = boxData
    }

    /// Dolby Vision profile number (e.g. 5, 8) encoded in the upper 7 bits of byte 10.
    public var profile: Int {
        guard boxData.count >= 13 else { return 0 }
        return Int(boxData[boxData.startIndex + 10] >> 1)
    }

    /// Whether the base layer can be decoded as standard HDR/SDR by players without Dolby Vision support.
    /// Profile 5 uses proprietary IPTPQc2 and is not base-layer compatible.
    public var isBaseLayerCompatible: Bool {
        guard boxData.count >= 13 else { return false }
        if profile == 4 || profile == 7 {
            return true
        }
        let compatID = Int(boxData[boxData.startIndex + 12] >> 4)
        return compatID != 0 && compatID != 15
    }
}

public enum DolbyVisionPatcher {
    private static let marks: Set<String> = ["dvcC", "dvvC", "dvwC"]
    private static let hevcEntries: Set<String> = ["hvc1", "hev1", "dvh1", "dvhe"]
    private static let visualEntries: Set<String> = ["hvc1", "hev1", "dvh1", "dvhe", "av01", "dav1"]
    /// VisualSampleEntry header: 8-byte box header + 78-byte fixed fields.
    private static let visualSampleEntryHeaderSize = 86
    private static let maxMoovBytes: UInt64 = 64 * 1024 * 1024

    private struct MP4Box {
        let offset: Int
        let size: Int
        let type: String

        var end: Int { offset + size }
    }

    /// Returns `true` if the MP4 at `url` contains a `dvcC`, `dvvC`, or `dvwC` box in its video sample entry.
    public static func hasDolbyVisionBox(in url: URL) -> Bool {
        find(in: url) != nil
    }

    /// Inspects the MP4 `moov` box for a Dolby Vision configuration box.
    public static func find(in url: URL) -> DolbyVisionConfiguration? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        guard let (_, moov) = readMoov(from: handle),
              let path = sampleEntryPath(in: moov),
              let entry = path.last else {
            return nil
        }

        let childBoxes = parseBoxes(in: moov, from: entry.offset + visualSampleEntryHeaderSize, to: entry.end)
        guard let mark = childBoxes.first(where: { marks.contains($0.type) && $0.size >= 13 }) else {
            return nil
        }

        let boxBytes = moov.subdata(in: mark.offset..<mark.end)
        return DolbyVisionConfiguration(entryType: entry.type, boxType: mark.type, boxData: boxBytes)
    }

    /// Restores a previously extracted Dolby Vision configuration box into `mergedURL` if not already present.
    public static func restore(_ config: DolbyVisionConfiguration, into mergedURL: URL) throws {
        if hasDolbyVisionBox(in: mergedURL) {
            return
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forUpdating: mergedURL)
        } catch {
            throw MediaKitError.writerFailed("无法打开输出文件补写杜比视界标记：\(error.localizedDescription)")
        }
        defer { try? handle.close() }

        guard let (moovOffset, moov) = readMoov(from: handle) else {
            throw MediaKitError.writerFailed("输出 MP4 缺少 moov，无法补写杜比视界标记")
        }
        guard let path = sampleEntryPath(in: moov), let entry = path.last else {
            throw MediaKitError.writerFailed("输出 MP4 缺少视频样本描述，无法补写杜比视界标记")
        }

        let cut = entry.end
        let insertedCount = config.boxData.count
        var patched = Data(capacity: moov.count + insertedCount)
        patched.append(moov.subdata(in: 0..<cut))
        patched.append(config.boxData)
        patched.append(moov.subdata(in: cut..<moov.count))

        for box in path {
            let newSize = UInt32(box.size + insertedCount)
            writeUInt32BE(newSize, into: &patched, at: box.offset)
        }

        if hevcEntries.contains(entry.type) {
            let targetEntryType = config.isBaseLayerCompatible ? "hvc1" : "dvh1"
            let fourCC = Array(targetEntryType.utf8)
            for i in 0..<4 {
                patched[entry.offset + 4 + i] = fourCC[i]
            }
        }

        let fileSize = try handle.seekToEnd()
        _ = fileSize
        try handle.write(contentsOf: patched)
        try handle.seek(toOffset: moovOffset + 4)
        try handle.write(contentsOf: Data("free".utf8))
    }

    // MARK: - MP4 Atom Helpers

    private static func readMoov(from handle: FileHandle) -> (offset: UInt64, data: Data)? {
        guard let fileLength = try? handle.seekToEnd() else {
            return nil
        }

        var offset: UInt64 = 0
        while offset + 8 <= fileLength {
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let header = try? handle.read(upToCount: 8),
                  header.count == 8 else {
                return nil
            }

            var boxSize = UInt64(readUInt32BE(in: header, at: 0))
            let boxType = readFourCC(in: header, at: 4)

            if boxSize == 1 {
                guard offset + 16 <= fileLength,
                      let ext = try? handle.read(upToCount: 8),
                      ext.count == 8 else {
                    return nil
                }
                boxSize = readUInt64BE(in: ext, at: 0)
            } else if boxSize == 0 {
                boxSize = fileLength - offset
            }

            guard boxSize >= 8, offset + boxSize <= fileLength else {
                return nil
            }

            if boxType == "moov" {
                guard boxSize <= maxMoovBytes else {
                    return nil
                }
                guard (try? handle.seek(toOffset: offset)) != nil,
                      let data = try? handle.read(upToCount: Int(boxSize)),
                      data.count == Int(boxSize) else {
                    return nil
                }
                return (offset, data)
            }

            offset += boxSize
        }
        return nil
    }

    private static func sampleEntryPath(in moov: Data) -> [MP4Box]? {
        let top = MP4Box(offset: 0, size: moov.count, type: "moov")
        let traks = parseBoxes(in: moov, from: 8, to: top.end).filter { $0.type == "trak" }

        for trak in traks {
            var path = [top, trak]
            var valid = true
            for container in ["mdia", "minf", "stbl", "stsd"] {
                guard let parent = path.last,
                      let child = parseBoxes(in: moov, from: parent.offset + 8, to: parent.end)
                        .first(where: { $0.type == container }) else {
                    valid = false
                    break
                }
                path.append(child)
            }
            guard valid, let stsd = path.last, stsd.type == "stsd" else {
                continue
            }

            // stsd FullBox header (8) + version/flags (4) + entry_count (4) = 16 bytes
            let entries = parseBoxes(in: moov, from: stsd.offset + 16, to: stsd.end)
            if let entry = entries.first(where: { visualEntries.contains($0.type) && $0.size >= visualSampleEntryHeaderSize }) {
                path.append(entry)
                return path
            }
        }
        return nil
    }

    private static func parseBoxes(in data: Data, from start: Int, to end: Int) -> [MP4Box] {
        var result: [MP4Box] = []
        var cursor = start
        while cursor + 8 <= end {
            let size = Int(readUInt32BE(in: data, at: cursor))
            if size < 8 || size > end - cursor {
                break
            }
            let type = readFourCC(in: data, at: cursor + 4)
            result.append(MP4Box(offset: cursor, size: size, type: type))
            cursor += size
        }
        return result
    }

    private static func readFourCC(in data: Data, at offset: Int) -> String {
        let base = data.startIndex + offset
        let bytes = [data[base], data[base + 1], data[base + 2], data[base + 3]]
        return String(bytes.map { Character(UnicodeScalar($0)) })
    }

    private static func readUInt32BE(in data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private static func readUInt64BE(in data: Data, at offset: Int) -> UInt64 {
        let high = UInt64(readUInt32BE(in: data, at: offset))
        let low = UInt64(readUInt32BE(in: data, at: offset + 4))
        return (high << 32) | low
    }

    private static func writeUInt32BE(_ value: UInt32, into data: inout Data, at offset: Int) {
        let base = data.startIndex + offset
        data[base] = UInt8((value >> 24) & 0xFF)
        data[base + 1] = UInt8((value >> 16) & 0xFF)
        data[base + 2] = UInt8((value >> 8) & 0xFF)
        data[base + 3] = UInt8(value & 0xFF)
    }
}
