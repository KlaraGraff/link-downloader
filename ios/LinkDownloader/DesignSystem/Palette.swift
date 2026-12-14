import SwiftUI

/// Theme preference mirroring Android / Desktop (`auto`, `light`, `dark`) plus OLED option.
enum AppThemeMode: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Warm Claude-aligned color palette matching Android `Theme.kt` and desktop `app/theme.py`.
struct Palette: Equatable, Sendable {
    let isDark: Bool
    let background: Color
    let sidebar: Color
    let surface: Color
    let subtle: Color
    let selected: Color
    let border: Color
    let borderStrong: Color
    let text: Color
    let textSecondary: Color
    let textTertiary: Color
    let textQuaternary: Color
    let brand: Color
    let accent: Color
    let onAccent: Color
    let tintAccent: Color
    let primary: Color
    let onPrimary: Color
    let ok: Color
    let error: Color
    let warning: Color
    let info: Color
    let scrim: Color

    static let light = Palette(
        isDark: false,
        background: Color(hex: 0xF9F9F7),
        sidebar: Color(hex: 0xF3F3F0),
        surface: .white,
        subtle: Color(hex: 0xF0EFEC),
        selected: Color(hex: 0xE7E6E1),
        border: Color(hex: 0x1E1E1D, alpha: 0.11),
        borderStrong: Color(hex: 0x1E1E1D, alpha: 0.20),
        text: Color(hex: 0x131313),
        textSecondary: Color(hex: 0x383835),
        textTertiary: Color(hex: 0x7B7974),
        textQuaternary: Color(hex: 0xA5A49A),
        brand: Color(hex: 0xD97757),
        accent: Color(hex: 0xC6613F),
        onAccent: .white,
        tintAccent: Color(hex: 0xD97757, alpha: 0.13),
        primary: Color(hex: 0x131313),
        onPrimary: Color(hex: 0xF9F9F7),
        ok: Color(hex: 0x3F7A2E),
        error: Color(hex: 0xC0392F),
        warning: Color(hex: 0x9A6A12),
        info: Color(hex: 0x256ABF),
        scrim: Color(hex: 0x131313, alpha: 0.32)
    )

    static let dark = Palette(
        isDark: true,
        background: Color(hex: 0x191919),
        sidebar: Color(hex: 0x1F1F1F),
        surface: Color(hex: 0x1F1F1F),
        subtle: Color(hex: 0x242424),
        selected: Color(hex: 0x404040),
        border: Color.white.opacity(0.10),
        borderStrong: Color.white.opacity(0.17),
        text: Color(hex: 0xF9F9F7),
        textSecondary: Color(hex: 0xC3C2B7),
        textTertiary: Color(hex: 0x97958D),
        textQuaternary: Color(hex: 0x6D6B67),
        brand: Color(hex: 0xD97757),
        accent: Color(hex: 0xC6613F),
        onAccent: .white,
        tintAccent: Color(hex: 0xD97757, alpha: 0.18),
        primary: Color(hex: 0xF9F9F7),
        onPrimary: Color(hex: 0x131313),
        ok: Color(hex: 0x8CC26A),
        error: Color(hex: 0xEB6263),
        warning: Color(hex: 0xDCAA4F),
        info: Color(hex: 0x5598E7),
        scrim: Color.black.opacity(0.55)
    )

    static let oled = Palette(
        isDark: true,
        background: .black,
        sidebar: .black,
        surface: Color(hex: 0x121212),
        subtle: Color(hex: 0x161616),
        selected: Color(hex: 0x1E1E1E),
        border: Color.white.opacity(0.12),
        borderStrong: Color.white.opacity(0.20),
        text: Color(hex: 0xE2E1DC),
        textSecondary: Color(hex: 0xB5B3AB),
        textTertiary: Color(hex: 0x8E8C85),
        textQuaternary: Color(hex: 0x64625D),
        brand: Color(hex: 0xD97757),
        accent: Color(hex: 0xC6613F),
        onAccent: Color(hex: 0xF4F3EF),
        tintAccent: Color(hex: 0xD97757, alpha: 0.16),
        primary: Color(hex: 0xD9D8D2),
        onPrimary: Color(hex: 0x121212),
        ok: Color(hex: 0x93B885),
        error: Color(hex: 0xE07A72),
        warning: Color(hex: 0xD6AD62),
        info: Color(hex: 0x86AEE0),
        scrim: Color.black.opacity(0.72)
    )

    static func resolve(colorScheme: ColorScheme, oledDark: Bool = false) -> Palette {
        switch colorScheme {
        case .dark:
            return oledDark ? .oled : .dark
        default:
            return .light
        }
    }
}

private struct PaletteEnvironmentKey: EnvironmentKey {
    static let defaultValue: Palette = .light
}

extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteEnvironmentKey.self] }
        set { self[PaletteEnvironmentKey.self] = newValue }
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}
