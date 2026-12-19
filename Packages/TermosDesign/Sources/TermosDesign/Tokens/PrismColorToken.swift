import SwiftUI

/// Every semantic color of the Prism direction.
///
/// A token is a `ShapeStyle`, so it can be passed to `foregroundStyle`, `fill` and `background`
/// directly and resolves against the color scheme, Increase Contrast and Reduce Transparency of
/// the environment it is drawn in. Use `rgba(in:)` or `color(in:)` where a plain `Color` is needed.
public enum PrismColorToken: String, CaseIterable, Sendable, ShapeStyle {
    case background
    case surface
    case surfaceOutline
    case field
    case controlHover
    case controlPressed
    case controlOutline
    case disabledFill
    case disabledInk
    case disabledOutline
    case inkPrimary
    case inkSecondary
    case inkTertiary
    /// Accent text, icons, focus rings and outlines on the window and glass surfaces.
    case accent
    case accentFill
    /// Text and glyphs drawn on an `accentFill` fill.
    case onAccent
    /// Text and glyphs drawn on a solid status color or a switch track.
    case onStatus
    case accentSoft
    case accentMark
    case emojiTile
    case glassSurface
    case glassFill
    case glassStrong
    case glassBright
    case sheetFill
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
    case switchTrackOff
    case switchTrackOn
    case switchThumb
    case switchThumbOn

    /// Tokens that are translucent fills over the window background. With Reduce Transparency
    /// they resolve to the same color composited over `background`, so text contrast is unchanged.
    public var isTranslucentSurface: Bool {
        switch self {
        case .glassSurface, .glassFill, .glassStrong, .glassBright, .sheetFill, .accentSoft, .field, .controlHover, .controlPressed: true
        default: false
        }
    }

    var usesGlassSurface: Bool {
        switch self {
        case .glassSurface, .glassFill, .glassStrong, .glassBright: true
        default: false
        }
    }

    public func rgba(in appearance: PrismAppearance) -> PrismRGBA {
        if usesGlassSurface && (appearance.reduceTransparency || appearance.increasedContrast) {
            return PrismColorToken.surface.rgba(in: appearance)
        }

        var value = PrismColorTable.entry(for: self).value(in: appearance)
        if appearance.accent != .violet {
            value = accented(value, in: appearance)
        }
        if appearance.reduceTransparency || appearance.increasedContrast {
            switch self {
            case .field, .controlHover, .controlPressed: return value.withAlpha(1)
            default: break
            }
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

    /// The violet `value` of this token under another accent.
    private func accented(_ value: PrismRGBA, in appearance: PrismAppearance) -> PrismRGBA {
        let accent = appearance.accent
        let fill = accent.fill(isDark: appearance.isDark, systemColor: appearance.systemAccent)
        let source = accent.lightSource(systemColor: appearance.systemAccent)
        switch self {
        case .accent:
            guard let ink = accent.ink else {
                // A bright macOS color brightens the selection tint under the text in dark appearance.
                let matched = value.tinted(with: source)
                return appearance.isDark ? matched.mixed(with: .lightLabel, amount: 0.15) : matched
            }
            return ink.value(in: appearance)
        case .accentFill, .accentMark: return fill
        case .onAccent: return fill.label
        case .accentSoft, .terminalSelection: return fill.withAlpha(value.alpha)
        case .background, .surface, .surfaceOutline, .field, .controlHover, .controlPressed, .controlOutline,
             .disabledFill, .disabledInk, .disabledOutline, .glassSurface, .glassFill, .glassStrong,
             .glassBright, .sheetFill, .rimHighlight, .scrim:
            return value.rotatingHue(to: source)
        default: return value
        }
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

    func value(in appearance: PrismAppearance) -> PrismRGBA {
        switch (appearance.isDark, appearance.increasedContrast) {
        case (false, false): light
        case (true, false): dark
        case (false, true): lightContrast ?? light
        case (true, true): darkContrast ?? dark
        }
    }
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
            PrismColorEntry(light: c(0xDFD7EE), dark: c(0x141022))
        case .surface:
            PrismColorEntry(light: c(0xF5F0FA), dark: c(0x242036))
        case .surfaceOutline:
            PrismColorEntry(light: c(0x524268, 0.16), dark: c(0xCCB6F5, 0.25), lightContrast: c(0x523C69, 0.52), darkContrast: c(0xD8C5F5, 0.55))
        case .field:
            PrismColorEntry(light: c(0xFDFCFF, 0.78), dark: c(0x322D45, 0.84))
        case .controlHover:
            PrismColorEntry(light: c(0xF4EFFF, 0.85), dark: c(0x37304A, 0.88))
        case .controlPressed:
            PrismColorEntry(light: c(0xEBE1FD, 0.90), dark: c(0x3E3455, 0.92))
        case .controlOutline:
            PrismColorEntry(light: c(0x6F5D80), dark: c(0xAA9AC1), lightContrast: c(0x5C4C71), darkContrast: c(0xC4B4D9))
        case .disabledFill:
            PrismColorEntry(light: c(0xE9E2F2), dark: c(0x2D273C))
        case .disabledInk:
            PrismColorEntry(light: c(0x6B6079), dark: c(0xB1A7C0), lightContrast: c(0x61556E), darkContrast: c(0xB7AAC7))
        case .disabledOutline:
            PrismColorEntry(light: c(0x998AA8), dark: c(0x827395), lightContrast: c(0x857493), darkContrast: c(0x9989AD))
        case .inkPrimary:
            PrismColorEntry(light: c(0x17151E), dark: c(0xF5F3FB), lightContrast: c(0x0B0A10), darkContrast: c(0xFFFFFF))
        case .inkSecondary:
            PrismColorEntry(light: c(0x47445A), dark: c(0xBDB9CC), lightContrast: c(0x2C2939), darkContrast: c(0xDCD9E8))
        case .inkTertiary:
            PrismColorEntry(light: c(0x595168), dark: c(0xB9B1CA), lightContrast: c(0x433F52), darkContrast: c(0xBDB9CC))
        case .accent, .accentFill:
            PrismColorEntry(light: c(0x5033CF), dark: c(0xB5A4FF), lightContrast: c(0x4425CD), darkContrast: c(0xBDADFF))
        case .onAccent, .onStatus:
            PrismColorEntry(light: c(0xFFFFFF), dark: c(0x0D0C13))
        case .accentSoft:
            PrismColorEntry(light: c(0x5033CF, 0.12), dark: c(0xB5A4FF, 0.18), lightContrast: c(0x4425CD, 0.16), darkContrast: c(0xBDADFF, 0.24))
        case .accentMark:
            PrismColorEntry(light: c(0xB59BFF), dark: c(0xB59BFF))
        case .emojiTile:
            PrismColorEntry(light: c(0xEFEFF1), dark: c(0x303134), lightContrast: c(0xE0E0E2), darkContrast: c(0x3B3B3D))
        case .glassSurface:
            PrismColorEntry(light: c(0xFFFFFF, 0.845), dark: c(0x272139, 0.91))
        case .glassFill:
            PrismColorEntry(light: c(0xFFFDFE, 0.85), dark: c(0x241E36, 0.90))
        case .glassStrong:
            PrismColorEntry(light: c(0xFFFFFF, 0.88), dark: c(0x2B2341, 0.92))
        case .glassBright:
            PrismColorEntry(light: c(0xFFFFFF, 0.91), dark: c(0x302844, 0.93))
        case .sheetFill:
            PrismColorEntry(light: c(0xE6DEF2, 0.93), dark: c(0x140E21, 0.98), lightContrast: c(0xE5DDF1, 0.98), darkContrast: c(0x130E20, 0.98))
        case .hairline:
            PrismColorEntry(light: c(0x171528, 0.09), dark: c(0xFFFFFF, 0.08), lightContrast: c(0x171528, 0.22), darkContrast: c(0xFFFFFF, 0.2))
        case .hairlineStrong:
            PrismColorEntry(light: c(0x171528, 0.14), dark: c(0xFFFFFF, 0.13), lightContrast: c(0x171528, 0.32), darkContrast: c(0xFFFFFF, 0.3))
        case .rimHighlight:
            PrismColorEntry(light: c(0xFFFFFF, 0.95), dark: c(0xE6D8FF, 0.55), lightContrast: c(0xFFFFFF, 1), darkContrast: c(0xFFFFFF, 0.5))
        case .rimSoft:
            PrismColorEntry(light: c(0xFFFFFF, 0.25), dark: c(0xFFFFFF, 0.04), lightContrast: c(0xFFFFFF, 0.5), darkContrast: c(0xFFFFFF, 0.12))
        case .scrim:
            PrismColorEntry(light: c(0xF0ECF8, 0.55), dark: c(0x06050C, 0.6))
        case .switchTrackOff:
            PrismColorEntry(light: c(0x7A7884), dark: c(0x77757F), lightContrast: c(0x62606B), darkContrast: c(0x85838D))
        case .switchTrackOn:
            PrismColorEntry(light: c(0x00883E), dark: c(0x32D978), lightContrast: c(0x00783A), darkContrast: c(0x49E587))
        case .switchThumb:
            PrismColorEntry(light: c(0xFFFFFF), dark: c(0xFFFFFF))
        case .switchThumbOn:
            PrismColorEntry(light: c(0xFFFFFF), dark: c(0x0D0C13))
        case .statusOkText:
            PrismColorEntry(light: c(0x00632F), dark: c(0x55E889), lightContrast: c(0x005828), darkContrast: c(0x77F6A3))
        case .statusOkRing:
            PrismColorEntry(light: c(0x008C40), dark: c(0x37F487), lightContrast: c(0x007937), darkContrast: c(0x57FFA1))
        case .statusWarnText:
            PrismColorEntry(light: c(0x804800), dark: c(0xFBBF24), lightContrast: c(0x733D00), darkContrast: c(0xFCD34D))
        case .statusWarnRing:
            PrismColorEntry(light: c(0xF5A524), dark: c(0xF5A524), lightContrast: c(0xD98A00), darkContrast: c(0xFBBF24))
        case .statusBadText:
            PrismColorEntry(light: c(0xAB0F2D), dark: c(0xFF8B98), lightContrast: c(0x970A24), darkContrast: c(0xFFA3AE))
        case .statusBadRing:
            PrismColorEntry(light: c(0xFF3B4E), dark: c(0xFF4757), lightContrast: c(0xE0283C), darkContrast: c(0xFF6B78))
        case .statusIdle:
            PrismColorEntry(light: c(0x595168), dark: c(0xB9B1CA), lightContrast: c(0x433F52), darkContrast: c(0xBDB9CC))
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
            PrismColorEntry(light: c(0x5033CF, 0.14), dark: c(0xB5A4FF, 0.22))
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
