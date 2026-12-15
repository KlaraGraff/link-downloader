import SwiftUI
import UIKit

/// Resolves built-in section icon keys (`app/history.py:BUILTIN_SECTIONS`), desktop/Android custom keys,
/// and native SF Symbols into valid renderable descriptors so no section icon ever renders blank (#47).
enum SectionIconCatalog {
    struct Descriptor: Equatable, Sendable {
        let systemImage: String
        let brandColorHex: UInt32?
        let usesPrimaryInk: Bool
        let usesMagnetShape: Bool
        let isBuiltin: Bool

        init(
            systemImage: String,
            brandColorHex: UInt32? = nil,
            usesPrimaryInk: Bool = false,
            usesMagnetShape: Bool = false,
            isBuiltin: Bool = false
        ) {
            self.systemImage = systemImage
            self.brandColorHex = brandColorHex
            self.usesPrimaryInk = usesPrimaryInk
            self.usesMagnetShape = usesMagnetShape
            self.isBuiltin = isBuiltin
        }
    }

    /// All 13 built-in section icon keys defined in `app/history.py:BUILTIN_SECTIONS`.
    static let builtinKeys: [String] = [
        "brand_bilibili",
        "brand_x",
        "brand_youtube",
        "brand_douyin",
        "brand_kuaishou",
        "brand_channels",
        "brand_baidupan",
        "brand_quark",
        "brand_123pan",
        "brand_mega",
        "brand_telegram",
        "magnet",
        "brand_pikpak"
    ]

    private static let builtinDescriptors: [String: Descriptor] = [
        "brand_bilibili": Descriptor(systemImage: "play.tv.fill", brandColorHex: 0xFB7299, isBuiltin: true),
        "brand_x": Descriptor(systemImage: "x.square.fill", usesPrimaryInk: true, isBuiltin: true),
        "brand_youtube": Descriptor(systemImage: "play.rectangle.fill", brandColorHex: 0xFF0000, isBuiltin: true),
        "brand_douyin": Descriptor(systemImage: "music.note", brandColorHex: 0xFE2C55, isBuiltin: true),
        "brand_kuaishou": Descriptor(systemImage: "video.fill", brandColorHex: 0xFF4906, isBuiltin: true),
        "brand_channels": Descriptor(systemImage: "play.circle.fill", brandColorHex: 0xFA9D3B, isBuiltin: true),
        "brand_baidupan": Descriptor(systemImage: "cloud.fill", brandColorHex: 0x06A7FF, isBuiltin: true),
        "brand_quark": Descriptor(systemImage: "icloud.fill", brandColorHex: 0x4E6EF2, isBuiltin: true),
        "brand_123pan": Descriptor(systemImage: "externaldrive.fill", brandColorHex: 0x2B78F6, isBuiltin: true),
        "brand_mega": Descriptor(systemImage: "m.circle.fill", brandColorHex: 0xD9272E, isBuiltin: true),
        "brand_telegram": Descriptor(systemImage: "paperplane.fill", brandColorHex: 0x26A5E4, isBuiltin: true),
        "magnet": Descriptor(systemImage: "link.circle.fill", brandColorHex: 0xE67E22, usesMagnetShape: true, isBuiltin: true),
        "brand_pikpak": Descriptor(systemImage: "shippingbox.fill", brandColorHex: 0x3B82F6, isBuiltin: true)
    ]

    /// Maps upstream desktop/Android `SECTION_ICONS` keys to native SF Symbols.
    private static let legacyAliases: [String: String] = [
        "music": "music.note",
        "game": "gamecontroller",
        "cap": "graduationcap",
        "news": "newspaper",
        "code": "chevron.left.forwardslash.chevron.right",
        "palette": "paintpalette",
        "sparkle": "sparkles",
        "smile": "face.smiling",
        "paw": "pawprint",
        "coffee": "cup.and.saucer",
        "food": "fork.knife",
        "plane": "airplane",
        "home": "house",
        "moon_star": "moon.stars"
    ]

    static func resolve(_ key: String) -> Descriptor {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Descriptor(systemImage: "folder")
        }
        if let builtin = builtinDescriptors[trimmed] {
            return builtin
        }
        if let mapped = legacyAliases[trimmed] {
            return Descriptor(systemImage: mapped)
        }
        if UIImage(systemName: trimmed) != nil {
            return Descriptor(systemImage: trimmed)
        }
        return Descriptor(systemImage: "folder")
    }

    /// Valid SF Symbol name for native `Menu` / `Label(..., systemImage:)` contexts.
    static func systemImage(for key: String) -> String {
        resolve(key).systemImage
    }
}

/// Small vector U-magnet glyph for the built-in `magnet` (BT 种子) section icon.
private struct MagnetGlyphShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let lineWidth = max(1.5, min(w, h) * 0.22)
        let inset = lineWidth / 2
        let leftX = rect.minX + inset + w * 0.12
        let rightX = rect.maxX - inset - w * 0.12
        let topY = rect.minY + h * 0.16
        let radius = (rightX - leftX) / 2
        let arcCenterY = rect.maxY - inset - radius - h * 0.04

        var path = Path()
        path.move(to: CGPoint(x: leftX, y: topY))
        path.addLine(to: CGPoint(x: leftX, y: arcCenterY))
        path.addArc(
            center: CGPoint(x: (leftX + rightX) / 2, y: arcCenterY),
            radius: radius,
            startAngle: .degrees(180),
            endAngle: .degrees(0),
            clockwise: true
        )
        path.addLine(to: CGPoint(x: rightX, y: topY))
        return path
    }
}

/// Unified section icon view supporting all 13 built-in platform keys, legacy keys, and SF Symbols (#47).
struct SectionIconView: View {
    let iconKey: String
    var size: CGFloat = 16
    var fallbackColor: Color? = nil
    var preferBrandColor: Bool = true

    @Environment(\.palette) private var palette

    var body: some View {
        let descriptor = SectionIconCatalog.resolve(iconKey)
        let tint = resolvedColor(for: descriptor)

        Group {
            if descriptor.usesMagnetShape {
                MagnetGlyphShape()
                    .stroke(
                        tint,
                        style: StrokeStyle(lineWidth: max(1.8, size * 0.16), lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: size, height: size)
            } else {
                Image(systemName: descriptor.systemImage)
                    .font(.system(size: size, weight: .medium))
                    .foregroundStyle(tint)
            }
        }
        .accessibilityHidden(true)
    }

    private func resolvedColor(for descriptor: SectionIconCatalog.Descriptor) -> Color {
        if preferBrandColor {
            if let hex = descriptor.brandColorHex {
                return Color(hex: hex)
            }
            if descriptor.usesPrimaryInk {
                return palette.text
            }
        }
        return fallbackColor ?? palette.textSecondary
    }
}
