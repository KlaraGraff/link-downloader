import CoreGraphics
import Foundation

// MARK: - Danmaku Layout Models (aligned with app/danmaku.py layout())

/// Danmaku movement / placement mode matching `app/danmaku.py`'s `kinds` mapping.
public enum DanmakuKind: Int, Sendable, Equatable, Codable, CaseIterable {
    /// Standard right-to-left scrolling danmaku (`mode` 1, 2, 3).
    case scroll = 0
    /// Reverse left-to-right scrolling danmaku (`mode` 6).
    case reverseScroll = 1
    /// Fixed top-centered danmaku (`mode` 5).
    case top = 2
    /// Fixed bottom-centered danmaku (`mode` 4).
    case bottom = 3

    public var isFixed: Bool {
        self == .top || self == .bottom
    }
}

/// A single pre-placed danmaku entry produced by `app/danmaku.py:layout()`.
///
/// JSON tuple format: `[startTime, kind, fontSize, colorRGB, estimatedWidth, row, text]`.
public struct DanmakuItem: Sendable, Equatable {
    public let startTime: Double
    public let kind: DanmakuKind
    public let fontSize: Double
    public let colorRGB: UInt32
    public let estimatedWidth: Double
    public let row: Int
    public let text: String

    public init(
        startTime: Double,
        kind: DanmakuKind,
        fontSize: Double,
        colorRGB: UInt32,
        estimatedWidth: Double,
        row: Int,
        text: String
    ) {
        self.startTime = max(0, startTime)
        self.kind = kind
        self.fontSize = max(1, fontSize)
        self.colorRGB = colorRGB & 0x00FF_FFFF
        self.estimatedWidth = max(0, estimatedWidth)
        self.row = max(0, row)
        self.text = text
    }

    public var redComponent: CGFloat {
        CGFloat((colorRGB >> 16) & 0xFF) / 255.0
    }

    public var greenComponent: CGFloat {
        CGFloat((colorRGB >> 8) & 0xFF) / 255.0
    }

    public var blueComponent: CGFloat {
        CGFloat(colorRGB & 0xFF) / 255.0
    }

    public func duration(in layout: DanmakuLayout) -> Double {
        kind.isFixed ? layout.fixedSeconds : layout.scrollSeconds
    }

    public func endTime(in layout: DanmakuLayout) -> Double {
        startTime + duration(in: layout)
    }
}

/// Complete danmaku layout table produced by Python `danmaku_prepare` (`danmaku_layout.json`)
/// or native Bilibili XML parsing.
public struct DanmakuLayout: Sendable, Equatable {
    public let canvasWidth: Int
    public let canvasHeight: Int
    public let baseFontSize: Double
    public let rowHeight: Double
    public let scrollSeconds: Double
    public let fixedSeconds: Double
    public let opacity: Double
    public let items: [DanmakuItem]
    public let hasSourceItems: Bool

    public init(
        canvasWidth: Int,
        canvasHeight: Int,
        baseFontSize: Double,
        rowHeight: Double,
        scrollSeconds: Double = DanmakuLayoutParser.defaultScrollSeconds,
        fixedSeconds: Double = DanmakuLayoutParser.defaultFixedSeconds,
        opacity: Double = DanmakuLayoutParser.defaultOpacity,
        items: [DanmakuItem],
        hasSourceItems: Bool? = nil
    ) {
        self.canvasWidth = max(2, canvasWidth)
        self.canvasHeight = max(2, canvasHeight)
        self.baseFontSize = max(8, baseFontSize)
        self.rowHeight = max(8, rowHeight)
        self.scrollSeconds = max(0.1, scrollSeconds)
        self.fixedSeconds = max(0.1, fixedSeconds)
        self.opacity = min(1.0, max(0.0, opacity))
        self.items = items
        self.hasSourceItems = hasSourceItems ?? !items.isEmpty
    }
}

// MARK: - Parser (JSON + Bilibili XML fallback)

/// Parses `danmaku_layout.json` produced by `app/danmaku.py:layout()` as well as raw Bilibili XML files.
public enum DanmakuLayoutParser {
    public static let defaultScrollSeconds: Double = 8.0
    public static let defaultFixedSeconds: Double = 4.0
    public static let defaultDisplayAreaPercent: Int = 75
    public static let defaultOpacity: Double = 0.82

    /// Loads and parses a `danmaku_layout.json` file from disk.
    public static func parseLayoutJSON(at url: URL) throws -> DanmakuLayout {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaKitError.unreadableInput("弹幕布局文件不存在：\(url.lastPathComponent)")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw MediaKitError.unreadableInput("无法读取弹幕布局文件：\(error.localizedDescription)")
        }
        return try parseLayoutJSON(data: data)
    }

    /// Parses JSON bytes matching `app/danmaku.py:layout()` output:
    /// `{"canvas": [w, h], "base": 46, "row_h": 52, "scroll_seconds": 8.0, "fixed_seconds": 4.0, "opacity": 0.82, "items": [[t, kind, fs, color, w, row, text], ...]}`.
    public static func parseLayoutJSON(data: Data) throws -> DanmakuLayout {
        let rawObject: Any
        do {
            rawObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw MediaKitError.unreadableInput("弹幕布局 JSON 解析失败：\(error.localizedDescription)")
        }

        guard let dict = rawObject as? [String: Any] else {
            throw MediaKitError.unreadableInput("弹幕布局 JSON 根节点必须为对象")
        }

        guard let canvasArray = dict["canvas"] as? [Any], canvasArray.count >= 2,
              let canvasW = intValue(canvasArray[0]),
              let canvasH = intValue(canvasArray[1]),
              canvasW > 0, canvasH > 0 else {
            throw MediaKitError.unreadableInput("弹幕布局 JSON 缺少有效的 canvas 尺寸")
        }

        let computedBase = Double(baseSize(width: canvasW, height: canvasH))
        let baseFont = doubleValue(dict["base"]) ?? computedBase
        guard let rowH = doubleValue(dict["row_h"]), rowH > 0 else {
            throw MediaKitError.unreadableInput("弹幕布局 JSON 缺少有效的 row_h")
        }

        let scrollSec = doubleValue(dict["scroll_seconds"]) ?? defaultScrollSeconds
        let fixedSec = doubleValue(dict["fixed_seconds"]) ?? defaultFixedSeconds
        let opacity = doubleValue(dict["opacity"]) ?? defaultOpacity

        guard scrollSec > 0, fixedSec > 0 else {
            throw MediaKitError.unreadableInput("弹幕布局 JSON 的显示时长必须大于 0")
        }

        guard let rawItems = dict["items"] as? [Any] else {
            throw MediaKitError.unreadableInput("弹幕布局 JSON 缺少 items 数组")
        }

        var items: [DanmakuItem] = []
        items.reserveCapacity(rawItems.count)

        for entry in rawItems {
            guard let tuple = entry as? [Any], tuple.count >= 7 else {
                continue
            }
            guard let t = doubleValue(tuple[0]), t.isFinite,
                  let kindRaw = intValue(tuple[1]),
                  let kind = DanmakuKind(rawValue: kindRaw),
                  let fs = doubleValue(tuple[2]), fs.isFinite, fs > 0,
                  let colorInt = int64Value(tuple[3]),
                  let estWidth = doubleValue(tuple[4]), estWidth.isFinite,
                  let row = intValue(tuple[5]),
                  let text = tuple[6] as? String else {
                continue
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            items.append(DanmakuItem(
                startTime: t,
                kind: kind,
                fontSize: fs,
                colorRGB: UInt32(truncatingIfNeeded: colorInt),
                estimatedWidth: estWidth,
                row: row,
                text: trimmed
            ))
        }

        // Preserve stable ordering by start time so compositor scan pointer is strictly monotonic.
        let sorted = items.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.startTime != rhs.element.startTime {
                    return lhs.element.startTime < rhs.element.startTime
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        return DanmakuLayout(
            canvasWidth: canvasW,
            canvasHeight: canvasH,
            baseFontSize: baseFont,
            rowHeight: rowH,
            scrollSeconds: scrollSec,
            fixedSeconds: fixedSec,
            opacity: opacity,
            items: sorted
        )
    }

    /// Auto-detects whether `url` contains `danmaku_layout.json` or raw Bilibili XML and parses accordingly.
    public static func parseAuto(
        at url: URL,
        videoWidth: Int,
        videoHeight: Int,
        displayAreaPercent: Int = defaultDisplayAreaPercent
    ) throws -> DanmakuLayout {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaKitError.unreadableInput("弹幕文件不存在：\(url.lastPathComponent)")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw MediaKitError.unreadableInput("无法读取弹幕文件：\(error.localizedDescription)")
        }
        let firstNonWhitespace = data.first { byte in
            byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0xEF && byte != 0xBB && byte != 0xBF
        }
        if firstNonWhitespace == UInt8(ascii: "{") {
            return try parseLayoutJSON(data: data)
        }
        return try parseXML(
            data: data,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            displayAreaPercent: displayAreaPercent
        )
    }

    /// Loads and lays out a raw Bilibili XML danmaku file using the same lane rules as `app/danmaku.py`.
    public static func parseXML(
        at url: URL,
        videoWidth: Int,
        videoHeight: Int,
        displayAreaPercent: Int = defaultDisplayAreaPercent
    ) throws -> DanmakuLayout {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaKitError.unreadableInput("弹幕 XML 文件不存在：\(url.lastPathComponent)")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw MediaKitError.unreadableInput("无法读取弹幕 XML 文件：\(error.localizedDescription)")
        }
        return try parseXML(
            data: data,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            displayAreaPercent: displayAreaPercent
        )
    }

    /// Parses raw Bilibili XML bytes and assigns non-overlapping lanes identically to `app/danmaku.py:layout()`.
    public static func parseXML(
        data: Data,
        videoWidth: Int,
        videoHeight: Int,
        displayAreaPercent: Int = defaultDisplayAreaPercent,
        fontScale: Double = 1,
        samplingStride: Int = 1,
        minimumWeight: Int = 0,
        opacity: Double = defaultOpacity
    ) throws -> DanmakuLayout {
        let cleaned = stripInvalidXMLControlBytes(from: data)
        let delegate = BilibiliXMLParserDelegate()
        let xmlParser = XMLParser(data: cleaned)
        xmlParser.delegate = delegate
        guard xmlParser.parse() else {
            let reason = xmlParser.parserError?.localizedDescription ?? "无效的 XML 格式"
            throw MediaKitError.unreadableInput("弹幕 XML 解析失败：\(reason)")
        }

        let area = min(100, max(10, displayAreaPercent))
        let canvas = canvasSize(videoWidth: videoWidth, videoHeight: videoHeight)
        let nominal = baseSize(width: canvas.width, height: canvas.height)
        let base = Int((Double(nominal) * min(3, max(0.5, fontScale))).rounded())
        let rowH = base + 6
        let eligible = delegate.entries.lazy.filter { minimumWeight == 0 || $0.weight >= minimumWeight }
        let sortedRaw = eligible.enumerated().compactMap {
            $0.offset.isMultiple(of: max(1, samplingStride)) ? $0.element : nil
        }.sorted { $0.time < $1.time }

        let placed = placeItems(
            sortedRaw,
            canvasWidth: canvas.width,
            canvasHeight: canvas.height,
            baseSize: base,
            area: area
        )

        return DanmakuLayout(
            canvasWidth: canvas.width,
            canvasHeight: canvas.height,
            baseFontSize: Double(base),
            rowHeight: Double(rowH),
            scrollSeconds: defaultScrollSeconds,
            fixedSeconds: defaultFixedSeconds,
            opacity: opacity,
            items: placed,
            hasSourceItems: !delegate.entries.isEmpty
        )
    }

    /// Matches `app/danmaku.py:canvas_size(width, height)` — minimum 1080p virtual canvas preserving aspect ratio.
    public static func canvasSize(videoWidth: Int, videoHeight: Int) -> (width: Int, height: Int) {
        guard videoWidth > 0, videoHeight > 0 else {
            return (1920, 1080)
        }
        if videoWidth >= videoHeight {
            let w = Int((1080.0 * Double(videoWidth) / Double(videoHeight) / 2.0).rounded()) * 2
            return (max(2, w), 1080)
        } else {
            let h = Int((1080.0 * Double(videoHeight) / Double(videoWidth) / 2.0).rounded()) * 2
            return (1080, max(2, h))
        }
    }

    /// Matches `app/danmaku.py:_base_size(width, height)`.
    static func baseSize(width: Int, height: Int) -> Int {
        max(12, Int((Double(min(width, height)) / 1080.0 * 46.0).rounded()))
    }

    /// Matches `app/danmaku.py:_text_width(text, size)`.
    static func estimatedTextWidth(_ text: String, fontSize: Double) -> Double {
        let scalars = text.unicodeScalars
        let wideCount = scalars.reduce(into: 0) { count, scalar in
            if scalar.value > 0x2E80 { count += 1 }
        }
        let narrowCount = scalars.count - wideCount
        return fontSize * (Double(wideCount) + Double(narrowCount) * 0.56)
    }

    // MARK: - Private Helpers

    private struct RawXMLEntry {
        let time: Double
        let mode: Int
        let weight: Int
        let size: Int
        let color: UInt32
        let text: String
    }

    private final class BilibiliXMLParserDelegate: NSObject, XMLParserDelegate {
        var entries: [RawXMLEntry] = []
        private var currentP: String?
        private var currentText = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if elementName == "d" {
                currentP = attributeDict["p"]
                currentText = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if currentP != nil {
                currentText.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard elementName == "d", let pAttr = currentP else { return }
            defer {
                currentP = nil
                currentText = ""
            }
            let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let parts = pAttr.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count >= 4,
                  let time = Double(parts[0]), time.isFinite,
                  let mode = Int(parts[1]),
                  let size = Int(parts[2]),
                  let colorRaw = Int64(parts[3]) else {
                return
            }
            // Skip advanced / scripted modes 7, 8, 9 (matching app/danmaku.py).
            guard mode != 7 && mode != 8 && mode != 9 else { return }
            entries.append(RawXMLEntry(
                time: max(0, time),
                mode: mode,
                weight: parts.count > 8 ? Int(parts[8]) ?? 0 : 0,
                size: size,
                color: UInt32(truncatingIfNeeded: colorRaw) & 0x00FF_FFFF,
                text: text
            ))
        }
    }

    private static func placeItems(
        _ entries: [RawXMLEntry],
        canvasWidth: Int,
        canvasHeight: Int,
        baseSize: Int,
        area: Int
    ) -> [DanmakuItem] {
        let rowHeight = baseSize + 6
        let rows = max(1, Int(Double(canvasHeight) * Double(area) / 100.0) / rowHeight)
        let fixedRows = area < defaultDisplayAreaPercent ? rows : max(1, canvasHeight / rowHeight)

        var scrollLane: [(start: Double, width: Double, speed: Double)?] = Array(repeating: nil, count: rows)
        var topLane = Array(repeating: 0.0, count: fixedRows)
        var bottomLane = Array(repeating: 0.0, count: fixedRows)

        var result: [DanmakuItem] = []
        result.reserveCapacity(entries.count)

        let cw = Double(canvasWidth)
        for entry in entries {
            let fs = Double(max(12, Int((Double(baseSize) * Double(entry.size) / 25.0).rounded())))
            let w = estimatedTextWidth(entry.text, fontSize: fs)

            if entry.mode == 4 || entry.mode == 5 {
                let isTop = entry.mode == 5
                if isTop {
                    guard let row = topLane.firstIndex(where: { $0 <= entry.time }) else { continue }
                    topLane[row] = entry.time + defaultFixedSeconds
                    result.append(DanmakuItem(
                        startTime: entry.time,
                        kind: .top,
                        fontSize: fs,
                        colorRGB: entry.color,
                        estimatedWidth: w,
                        row: row,
                        text: entry.text
                    ))
                } else {
                    guard let row = bottomLane.firstIndex(where: { $0 <= entry.time }) else { continue }
                    bottomLane[row] = entry.time + defaultFixedSeconds
                    result.append(DanmakuItem(
                        startTime: entry.time,
                        kind: .bottom,
                        fontSize: fs,
                        colorRGB: entry.color,
                        estimatedWidth: w,
                        row: row,
                        text: entry.text
                    ))
                }
                continue
            }

            let speed = (cw + w) / defaultScrollSeconds
            var chosenRow: Int?
            for i in 0..<scrollLane.count {
                guard let prev = scrollLane[i] else {
                    chosenRow = i
                    break
                }
                let entered = entry.time >= prev.start + prev.width / prev.speed
                let noCatch = entry.time + cw / speed >= prev.start + defaultScrollSeconds
                if entered && noCatch {
                    chosenRow = i
                    break
                }
            }
            guard let row = chosenRow else { continue }
            scrollLane[row] = (entry.time, w, speed)
            let kind: DanmakuKind = entry.mode == 6 ? .reverseScroll : .scroll
            result.append(DanmakuItem(
                startTime: entry.time,
                kind: kind,
                fontSize: fs,
                colorRGB: entry.color,
                estimatedWidth: w,
                row: row,
                text: entry.text
            ))
        }
        return result
    }

    private static func stripInvalidXMLControlBytes(from data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count)
        for byte in data {
            // Strip ASCII control chars invalid in XML 1.0 (0x00-0x08, 0x0B, 0x0C, 0x0E-0x1F).
            if byte <= 0x08 || byte == 0x0B || byte == 0x0C || (byte >= 0x0E && byte <= 0x1F) {
                continue
            }
            out.append(byte)
        }
        return out
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let n = value as? NSNumber {
            // Exclude booleans masquerading as NSNumber.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.doubleValue
        }
        if let s = value as? String {
            return Double(s)
        }
        return nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.intValue
        }
        if let s = value as? String {
            return Int(s)
        }
        return nil
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.int64Value
        }
        if let s = value as? String {
            return Int64(s)
        }
        return nil
    }
}
