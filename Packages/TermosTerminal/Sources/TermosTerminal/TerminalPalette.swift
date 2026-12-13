import AppKit
import SwiftUI

/// An RGB triple stored as 0xRRGGBB.
public typealias TerminalHexColor = UInt32

/// A 16 color ANSI palette with the surrounding surface colors.
///
/// The five built-ins are widely used schemes under permissive licenses.
/// Each names its source in its doc comment.
public struct TerminalPalette: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { name }

    public let name: String
    /// ANSI colors 0 through 15 in order.
    public let ansi: [TerminalHexColor]
    public let foreground: TerminalHexColor
    public let background: TerminalHexColor
    public let cursor: TerminalHexColor
    public let selection: TerminalHexColor

    public init(
        name: String,
        ansi: [TerminalHexColor],
        foreground: TerminalHexColor,
        background: TerminalHexColor,
        cursor: TerminalHexColor,
        selection: TerminalHexColor
    ) {
        precondition(ansi.count == 16)
        self.name = name
        self.ansi = ansi
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.selection = selection
    }

    public var isLight: Bool {
        NSColor(hex: background).isLight
    }

    /// Text on the selection: the palette's text color when it reads well there.
    public var selectionText: TerminalHexColor { Self.readable(foreground, on: selection) }

    /// The match a find step moved to: dark text on amber, or on orange in a light palette,
    /// so it stands out from the background, the other matches and a selection.
    public var currentMatch: TerminalHexColor { isLight ? 0xE8890C : 0xF5A524 }
    public var currentMatchText: TerminalHexColor { Self.darkText }

    /// The other matches of a search: a yellow tint on light palettes, a dim amber on dark.
    public var searchMatch: TerminalHexColor {
        isLight ? Self.mix(0xFFD84A, into: background, amount: 0.6)
            : Self.mix(0xF5A524, into: background, amount: 0.32)
    }
    public var searchMatchText: TerminalHexColor { Self.readable(foreground, on: searchMatch) }

    private static let darkText: TerminalHexColor = 0x17151E
    private static let lightText: TerminalHexColor = 0xF4F2F8

    /// `preferred` when it reaches the WCAG AA ratio on `background`, otherwise whichever
    /// of near black and near white reads better there.
    static func readable(_ preferred: TerminalHexColor, on background: TerminalHexColor) -> TerminalHexColor {
        if contrast(preferred, background) >= 4.5 { return preferred }
        return contrast(darkText, background) >= contrast(lightText, background) ? darkText : lightText
    }

    /// WCAG contrast ratio of two sRGB colors.
    static func contrast(_ a: TerminalHexColor, _ b: TerminalHexColor) -> Double {
        func luminance(_ color: TerminalHexColor) -> Double {
            func linear(_ shift: TerminalHexColor) -> Double {
                let value = Double((color >> shift) & 0xFF) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    static func mix(_ color: TerminalHexColor, into base: TerminalHexColor, amount: Double) -> TerminalHexColor {
        func channel(_ shift: TerminalHexColor) -> TerminalHexColor {
            let a = Double((color >> shift) & 0xFF)
            let b = Double((base >> shift) & 0xFF)
            return TerminalHexColor((b + (a - b) * amount).rounded()) << shift
        }
        return channel(16) | channel(8) | channel(0)
    }

    public var swiftUIColors: (foreground: Color, background: Color, cursor: Color, selection: Color) {
        let fg: Color = Color(hex: foreground)
        let bg: Color = Color(hex: background)
        let cur: Color = Color(hex: cursor)
        let sel: Color = Color(hex: selection)
        return (foreground: fg, background: bg, cursor: cur, selection: sel)
    }

    public var nsColors: (foreground: NSColor, background: NSColor, cursor: NSColor, selection: NSColor) {
        let fg = NSColor(hex: foreground)
        let bg = NSColor(hex: background)
        let cur = NSColor(hex: cursor)
        let sel = NSColor(hex: selection)
        return (foreground: fg, background: bg, cursor: cur, selection: sel)
    }

    /// Dracula, MIT license, https://github.com/dracula/dracula-theme.
    public static let dracula = TerminalPalette(
        name: "Dracula",
        ansi: [
            0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C,
            0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2,
            0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5,
            0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF,
        ],
        foreground: 0xF8F8F2,
        background: 0x282A36,
        cursor: 0xFF79C6,
        selection: 0x44475A
    )

    /// Solarized Dark, MIT license, https://github.com/altercation/solarized.
    public static let solarizedDark = TerminalPalette(
        name: "Solarized Dark",
        ansi: [
            0x073642, 0xDC322F, 0x859900, 0xB58900,
            0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
            0x002B36, 0xCB4B16, 0x586E75, 0x657B83,
            0x839496, 0x6C71C4, 0x93A1A4, 0xFDF6E3,
        ],
        foreground: 0x839496,
        background: 0x002B36,
        cursor: 0x93A1A4,
        selection: 0x073642
    )

    /// Nord, MIT license, https://github.com/nordtheme/nord.
    public static let nord = TerminalPalette(
        name: "Nord",
        ansi: [
            0x3B4252, 0xBF616A, 0xA3BE8C, 0xEBCB8B,
            0x81A1C1, 0xB48EAD, 0x88C0D0, 0xE5E9F0,
            0x4C566A, 0xBF616A, 0xA3BE8C, 0xEBCB8B,
            0x81A1C1, 0xB48EAD, 0x8FBCBB, 0xECEFF4,
        ],
        foreground: 0xD8DEE9,
        background: 0x2E3440,
        cursor: 0x88C0D0,
        selection: 0x434C5E
    )

    /// Gruvbox Dark, MIT license, https://github.com/morhetz/gruvbox.
    public static let gruvboxDark = TerminalPalette(
        name: "Gruvbox Dark",
        ansi: [
            0x282828, 0xCC241D, 0x98971A, 0xD79921,
            0x458588, 0xB16286, 0x689D6A, 0xA89984,
            0x928374, 0xFB4934, 0xB8BB26, 0xFABD2F,
            0x83A598, 0xD3869B, 0x8EC07C, 0xFBF1C7,
        ],
        foreground: 0xEBDBB2,
        background: 0x282828,
        cursor: 0xFE8019,
        selection: 0x3C3836
    )

    /// Solarized Light, MIT license, https://github.com/altercation/solarized.
    public static let solarizedLight = TerminalPalette(
        name: "Solarized Light",
        ansi: [
            0x073642, 0xDC322F, 0x859900, 0xB58900,
            0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
            0x002B36, 0xCB4B16, 0x586E75, 0x657B83,
            0x839496, 0x6C71C4, 0x93A1A4, 0xFDF6E3,
        ],
        foreground: 0x657B83,
        background: 0xFDF6E3,
        cursor: 0x586E75,
        selection: 0xEEE8D5
    )

    /// The palettes shipped with the app, in menu order.
    public static let builtIn: [TerminalPalette] = [
        .dracula, .solarizedDark, .nord, .gruvboxDark, .solarizedLight,
    ]
}

extension Color {
    public init(hex: TerminalHexColor) {
        let red = Double((hex >> 16) & 0xFF) / 255
        let green = Double((hex >> 8) & 0xFF) / 255
        let blue = Double(hex & 0xFF) / 255
        self.init(.sRGB, red: red, green: green, blue: blue)
    }
}

extension NSColor {
    public convenience init(hex: TerminalHexColor) {
        let red = CGFloat((hex >> 16) & 0xFF) / 255
        let green = CGFloat((hex >> 8) & 0xFF) / 255
        let blue = CGFloat(hex & 0xFF) / 255
        self.init(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    fileprivate var isLight: Bool {
        guard let rgb = usingColorSpace(.sRGB) else { return false }
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        rgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b > 0.5
    }
}
