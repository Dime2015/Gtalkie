import CoreText
import SwiftUI
import UIKit

enum ResponseFontStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case sans
    case serif

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .sans: return "无衬线"
        case .serif: return "衬线"
        }
    }
}

enum GtalkieTheme {
    // MARK: - Calibrated from User's Orca Claude Light & Dark Themes

    static let canvas = adaptiveColor(light: 0xFAF9F5, dark: 0x191919)
    static let surface = adaptiveColor(light: 0xFFFFFF, dark: 0x2C2C2C)
    static let surfaceSunk = adaptiveColor(light: 0xF0EEE6, dark: 0x2B2B2A)
    static let composerSurface = adaptiveColor(light: 0xFFFFFF, dark: 0x262523)

    static let sidebarBg = adaptiveColor(light: 0xF2F0E8, dark: 0x272522)
    static let sidebarActive = adaptiveColor(light: 0xE3E0D6, dark: 0x3D3B36)
    static let sidebarBorder = adaptiveColor(light: 0xDFDDD5, dark: 0x383632)

    static let userBubble = adaptiveColor(light: 0xEFEDE6, dark: 0x2C2C2B)

    static let ink = adaptiveColor(light: 0x111110, dark: 0xF5F4F0)
    static let secondary = adaptiveColor(light: 0x5E5D59, dark: 0xB5B3AA)
    static let tertiary = adaptiveColor(light: 0x6B6A64, dark: 0x96948E)
    static let hairline = adaptiveColor(light: 0xE0DED8, dark: 0x363634)
    static let inputBorder = adaptiveColor(light: 0xD7D5CE, dark: 0x454542)

    static let clay = adaptiveColor(light: 0xD97757, dark: 0xD97757)
    static let errorRed = adaptiveColor(light: 0xC22D2D, dark: 0xE86C6C)

    static let cta = adaptiveColor(light: 0x141413, dark: 0xF5F4F0)
    static let ctaInk = adaptiveColor(light: 0xFAF9F5, dark: 0x141413)

    static let activeParagraphWash = adaptiveColor(light: 0xF0EDE4, dark: 0x22211F)

    // Semantic aliases
    static let surfaceSecondary = surfaceSunk
    static let surfaceElevated = surface
    static let inkPrimary = ink
    static let inkSecondary = secondary
    static let inkMuted = tertiary
    static let accent = clay
    static let accentSoft = surfaceSunk
    static let border = hairline

    // MARK: - Font Registration

    @MainActor private static var hasRegisteredFonts = false

    @MainActor
    static func registerBundledFonts() {
        guard !hasRegisteredFonts else { return }
        hasRegisteredFonts = true

        let bundledNames = [
            "NotoSerifSC",
            "AnthropicSans-Variable",
            "AnthropicSerif-Variable"
        ]
        for name in bundledNames {
            if let url = Bundle.main.url(forResource: name, withExtension: "ttf") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
        #if targetEnvironment(simulator)
        let simSongti = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Songti.ttc")
        if FileManager.default.fileExists(atPath: simSongti.path) {
            CTFontManagerRegisterFontsForURL(simSongti as CFURL, .process, nil)
        }
        #endif
    }

    // MARK: - Mixed EN/CN Typography (Anthropic Sans/Serif + PingFang SC / Noto Serif SC)

    static func sansUIFont(size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
        let optical = size >= 24 ? "Display" : "Text"
        let weightSuffix: String
        let cjkName: String
        switch weight {
        case .ultraLight, .thin, .light:
            weightSuffix = "Light"
            cjkName = "PingFangSC-Light"
        case .medium:
            weightSuffix = "Medium"
            cjkName = "PingFangSC-Medium"
        case .semibold:
            weightSuffix = "Semibold"
            cjkName = "PingFangSC-Semibold"
        case .bold, .heavy, .black:
            weightSuffix = "Bold"
            cjkName = "PingFangSC-Semibold"
        default:
            weightSuffix = "Regular"
            cjkName = "PingFangSC-Regular"
        }

        let psName = "AnthropicSansVariable-\(optical)\(weightSuffix)"
        let fallbackPS = "AnthropicSansVariable-Text\(weightSuffix)"
        let base = UIFont(name: psName, size: size)
            ?? UIFont(name: fallbackPS, size: size)
            ?? UIFont.systemFont(ofSize: size, weight: weight)

        if UIFont(name: cjkName, size: size) != nil {
            let cascade = UIFontDescriptor(name: cjkName, size: size)
            let combined = base.fontDescriptor.addingAttributes([.cascadeList: [cascade]])
            return UIFont(descriptor: combined, size: size)
        }
        return base
    }

    static func serifUIFont(size: CGFloat, bold: Bool = false) -> UIFont {
        let optical = size >= 24 ? "Display" : "Text"
        let weightSuffix = bold ? "Semibold" : "Regular"
        let psName = "AnthropicSerifVariable-\(optical)\(weightSuffix)"
        let fallbackPS = "AnthropicSerifVariable-Text\(weightSuffix)"

        let latinBase: UIFont = {
            if let f = UIFont(name: psName, size: size) ?? UIFont(name: fallbackPS, size: size) {
                return f
            }
            let sys = UIFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
            if let d = sys.fontDescriptor.withDesign(.serif) {
                return UIFont(descriptor: d, size: size)
            }
            return UIFont(name: bold ? "Georgia-Bold" : "Georgia", size: size) ?? sys
        }()

        let primaryCJK = bold ? "NotoSerifSC-Bold" : "NotoSerifSC-Regular"
        let fallbackCJK = bold ? "STSongti-SC-Bold" : "STSongti-SC-Regular"

        var cascades: [UIFontDescriptor] = []
        if UIFont(name: primaryCJK, size: size) != nil {
            cascades.append(UIFontDescriptor(name: primaryCJK, size: size))
        }
        if UIFont(name: fallbackCJK, size: size) != nil {
            cascades.append(UIFontDescriptor(name: fallbackCJK, size: size))
        }
        guard !cascades.isEmpty else { return latinBase }
        let combined = latinBase.fontDescriptor.addingAttributes([.cascadeList: cascades])
        return UIFont(descriptor: combined, size: size)
    }

    private static func mapWeight(_ weight: Font.Weight) -> UIFont.Weight {
        switch weight {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        default: return .regular
        }
    }

    static func brandSerifFont(size: CGFloat = 24) -> Font {
        Font(serifUIFont(size: size, bold: true))
    }

    static func greetingSerifFont(size: CGFloat = 27) -> Font {
        Font(serifUIFont(size: size, bold: false))
    }

    static func displayFont(size: CGFloat = 28, style: ResponseFontStyle = .sans) -> Font {
        style == .serif ? Font(serifUIFont(size: size, bold: false)) : Font(sansUIFont(size: size, weight: .regular))
    }

    static func titleFont(size: CGFloat = 22, style: ResponseFontStyle = .sans) -> Font {
        style == .serif ? Font(serifUIFont(size: size, bold: true)) : Font(sansUIFont(size: size, weight: .semibold))
    }

    static func voiceUIFont(size: CGFloat = 16.0, style: ResponseFontStyle = .sans) -> UIFont {
        style == .serif ? serifUIFont(size: size, bold: false) : sansUIFont(size: size, weight: .regular)
    }

    static func voiceFont(size: CGFloat = 16.0, style: ResponseFontStyle = .sans) -> Font {
        Font(voiceUIFont(size: size, style: style))
    }

    static func figureFont(size: CGFloat = 54) -> Font {
        Font(serifUIFont(size: size, bold: false)).monospacedDigit()
    }

    static func numFont(size: CGFloat = 20) -> Font {
        Font(serifUIFont(size: size, bold: false)).monospacedDigit()
    }

    static func rowTitleFont(size: CGFloat = 15.5) -> Font {
        Font(sansUIFont(size: size, weight: .medium))
    }

    static func uiFont(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        Font(sansUIFont(size: size, weight: mapWeight(weight)))
    }

    static func adaptiveColor(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(hex & 0xFF) / 255.0,
                alpha: 1.0
            )
        })
    }
}
