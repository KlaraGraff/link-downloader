import SwiftUI

/// Typography tokens reusing bundled OFL VDSerif / VDSans fonts with system CJK fallback.
enum AppTypography {
    static func serif(size: CGFloat, weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .title) -> Font {
        let name: String
        switch weight {
        case .semibold, .bold, .heavy, .black:
            name = "VDSerif-SemiBold"
        default:
            name = "VDSerif-Regular"
        }
        return .custom(name, size: size, relativeTo: style)
    }

    static func sans(size: CGFloat, weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        let name: String
        switch weight {
        case .semibold, .bold, .heavy, .black:
            name = "VDSans-SemiBold"
        case .medium:
            name = "VDSans-Medium"
        default:
            name = "VDSans-Regular"
        }
        return .custom(name, size: size, relativeTo: style)
    }

    static let greeting = serif(size: 30, weight: .regular, relativeTo: .largeTitle)
    static let brandTitle = serif(size: 24, weight: .regular, relativeTo: .title2)
    static let composerInput = sans(size: 16, weight: .regular, relativeTo: .body)
    static let sectionHeader = sans(size: 13, weight: .semibold, relativeTo: .footnote)
}
