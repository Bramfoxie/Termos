import SwiftUI

/// Every semantic color of the Prism direction.
///
/// A token is a `ShapeStyle`, so it can be passed to `foregroundStyle`, `fill` and `background`
/// directly and resolves against the color scheme, Increase Contrast and Reduce Transparency of
/// the environment it is drawn in. Use `rgba(in:)` or `color(in:)` where a plain `Color` is needed.
public enum PrismColorToken: String, CaseIterable, Sendable, ShapeStyle {
    case background
    case inkPrimary
    case inkSecondary
    case inkTertiary
    case accent
    /// Text and glyphs drawn on an `accent` fill.
    case onAccent
    case accentSoft
    case glassFill
    case glassStrong
    /// The raised thumb of segmented controls and selected toolbar items.
    case glassBright
    case sheetFill
    case field
    case hairline
    case hairlineStrong
    /// Bright end of the glass rim light.
    case rimHighlight
    /// Dim middle of the glass rim light.
    case rimSoft
    case scrim
    case statusOkText
    case statusOkRing
    case statusWarnText
    case statusWarnRing
    case statusBadText
    case statusBadRing
    case statusIdle
    case terminalBackground
    case terminalForeground
    case terminalDim
    case terminalRed
    case terminalGreen
    case terminalYellow
    case terminalBlue
    case terminalMagenta
    case terminalCyan
    case terminalSelection

    /// Tokens that are translucent fills over the window background. With Reduce Transparency
    /// they resolve to the same color composited over `background`, so text contrast is unchanged.
    public var isTranslucentSurface: Bool {
        switch self {
        case .glassFill, .glassStrong, .glassBright, .sheetFill, .field, .accentSoft: true
        default: false
        }
    }

    public func rgba(in appearance: PrismAppearance) -> PrismRGBA {
        let entry = PrismColorTable.entry(for: self)
        var value: PrismRGBA
        switch (appearance.isDark, appearance.increasedContrast) {
        case (false, false): value = entry.light
        case (true, false): value = entry.dark
        case (false, true): value = entry.lightContrast ?? entry.light
        case (true, true): value = entry.darkContrast ?? entry.dark
        }
        if appearance.reduceTransparency {
            if isTranslucentSurface {
                value = value.composited(over: PrismColorToken.background.rgba(in: appearance))
            } else if self == .scrim {
                value = value.withAlpha(max(value.alpha, 0.86))
            }
        }
        return value
    }

    public func color(in appearance: PrismAppearance) -> Color {
        rgba(in: appearance).color
    }

    public func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        rgba(in: environment.prismAppearance).resolved
    }
}

struct PrismColorEntry {
    var light: PrismRGBA
    var dark: PrismRGBA
    var lightContrast: PrismRGBA?
    var darkContrast: PrismRGBA?
}

enum PrismColorTable {
    private static func c(_ hex: UInt32, _ alpha: Double = 1) -> PrismRGBA {
        PrismRGBA(hex: hex, alpha: alpha)
    }

    // Increase Contrast values darken (light) or brighten (dark) every ink and make
    // glass close to opaque. A missing value falls back to the normal one.
    static func entry(for token: PrismColorToken) -> PrismColorEntry {
        switch token {
        case .background:
            PrismColorEntry(light: c(0xF6F4F9), dark: c(0x0D0C13))
        case .inkPrimary:
            PrismColorEntry(light: c(0x17151E), dark: c(0xF5F3FB), lightContrast: c(0x0B0A10), darkContrast: c(0xFFFFFF))
        case .inkSecondary:
            PrismColorEntry(light: c(0x47445A), dark: c(0xBDB9CC), lightContrast: c(0x2C2939), darkContrast: c(0xDCD9E8))
        case .inkTertiary:
            PrismColorEntry(light: c(0x656274), dark: c(0x9894AA), lightContrast: c(0x433F52), darkContrast: c(0xBDB9CC))
        case .accent:
            PrismColorEntry(light: c(0x6246EA), dark: c(0x8F7CFF), lightContrast: c(0x4B2FD6), darkContrast: c(0xA99BFF))
        case .onAccent:
            PrismColorEntry(light: c(0xFFFFFF), dark: c(0x0D0C13))
        case .accentSoft:
            PrismColorEntry(light: c(0x6246EA, 0.12), dark: c(0x8F7CFF, 0.18), lightContrast: c(0x4B2FD6, 0.16), darkContrast: c(0xA99BFF, 0.24))
        case .glassFill:
            PrismColorEntry(light: c(0xFFFFFF, 0.56), dark: c(0x26233A, 0.48), lightContrast: c(0xFFFFFF, 0.82), darkContrast: c(0x26233A, 0.82))
        case .glassStrong:
            PrismColorEntry(light: c(0xFFFFFF, 0.74), dark: c(0x2E2B3E, 0.62), lightContrast: c(0xFFFFFF, 0.9), darkContrast: c(0x2E2B3E, 0.9))
        case .glassBright:
            PrismColorEntry(light: c(0xFFFFFF, 0.9), dark: c(0x3A364C, 0.82), lightContrast: c(0xFFFFFF, 0.96), darkContrast: c(0x3A364C, 0.95))
        case .sheetFill:
            PrismColorEntry(light: c(0xFAF9FD, 0.93), dark: c(0x1C1A28, 0.93), lightContrast: c(0xFAF9FD, 0.98), darkContrast: c(0x1C1A28, 0.98))
        case .field:
            PrismColorEntry(light: c(0xFFFFFF, 0.7), dark: c(0xFFFFFF, 0.06), lightContrast: c(0xFFFFFF, 0.9), darkContrast: c(0xFFFFFF, 0.12))
        case .hairline:
            PrismColorEntry(light: c(0x171528, 0.09), dark: c(0xFFFFFF, 0.08), lightContrast: c(0x171528, 0.22), darkContrast: c(0xFFFFFF, 0.2))
        case .hairlineStrong:
            PrismColorEntry(light: c(0x171528, 0.14), dark: c(0xFFFFFF, 0.13), lightContrast: c(0x171528, 0.32), darkContrast: c(0xFFFFFF, 0.3))
        case .rimHighlight:
            PrismColorEntry(light: c(0xFFFFFF, 0.95), dark: c(0xFFFFFF, 0.30), lightContrast: c(0xFFFFFF, 1), darkContrast: c(0xFFFFFF, 0.5))
        case .rimSoft:
            PrismColorEntry(light: c(0xFFFFFF, 0.25), dark: c(0xFFFFFF, 0.04), lightContrast: c(0xFFFFFF, 0.5), darkContrast: c(0xFFFFFF, 0.12))
        case .scrim:
            PrismColorEntry(light: c(0xF0ECF8, 0.55), dark: c(0x06050C, 0.6))
        case .statusOkText:
            // #17883E from the Prism table is 4.15:1 on the light background; #137B38 reaches 4.9:1.
            PrismColorEntry(light: c(0x137B38), dark: c(0x4ADE80), lightContrast: c(0x0E6B2F), darkContrast: c(0x6EE7A0))
        case .statusOkRing:
            PrismColorEntry(light: c(0x28C35A), dark: c(0x34D46A), lightContrast: c(0x1E9E47), darkContrast: c(0x4ADE80))
        case .statusWarnText:
            PrismColorEntry(light: c(0xA35F00), dark: c(0xFBBF24), lightContrast: c(0x8A4F00), darkContrast: c(0xFCD34D))
        case .statusWarnRing:
            PrismColorEntry(light: c(0xF5A524), dark: c(0xF5A524), lightContrast: c(0xD98A00), darkContrast: c(0xFBBF24))
        case .statusBadText:
            PrismColorEntry(light: c(0xC8102E), dark: c(0xFF6B78), lightContrast: c(0xA80C25), darkContrast: c(0xFF8A94))
        case .statusBadRing:
            PrismColorEntry(light: c(0xFF3B4E), dark: c(0xFF4757), lightContrast: c(0xE0283C), darkContrast: c(0xFF6B78))
        case .statusIdle:
            PrismColorEntry(light: c(0x656274), dark: c(0x9894AA), lightContrast: c(0x433F52), darkContrast: c(0xBDB9CC))
        case .terminalBackground:
            PrismColorEntry(light: c(0xFBF9F6), dark: c(0x12101A))
        case .terminalForeground:
            PrismColorEntry(light: c(0x25222E), dark: c(0xE7E4F1), lightContrast: c(0x15131C), darkContrast: c(0xF5F3FB))
        case .terminalDim:
            PrismColorEntry(light: c(0x6C6877), dark: c(0x8C889C), lightContrast: c(0x4F4B5A), darkContrast: c(0xB0ACC0))
        case .terminalRed:
            PrismColorEntry(light: c(0xC9283F), dark: c(0xFF7186))
        case .terminalGreen:
            PrismColorEntry(light: c(0x17824F), dark: c(0x5FE3A1))
        case .terminalYellow:
            PrismColorEntry(light: c(0x946400), dark: c(0xFFD27A))
        case .terminalBlue:
            PrismColorEntry(light: c(0x2C5BCB), dark: c(0x84A9FF))
        case .terminalMagenta:
            PrismColorEntry(light: c(0x8A3BC4), dark: c(0xCF9BFF))
        case .terminalCyan:
            PrismColorEntry(light: c(0x0D7A8A), dark: c(0x62D8EA))
        case .terminalSelection:
            PrismColorEntry(light: c(0x6246EA, 0.14), dark: c(0x8F7CFF, 0.22))
        }
    }
}

extension ShapeStyle where Self == PrismColorToken {
    public static var prismBackground: PrismColorToken { .background }
    public static var prismInk: PrismColorToken { .inkPrimary }
    public static var prismInkSecondary: PrismColorToken { .inkSecondary }
    public static var prismInkTertiary: PrismColorToken { .inkTertiary }
    public static var prismAccent: PrismColorToken { .accent }
    public static var prismHairline: PrismColorToken { .hairline }
}
