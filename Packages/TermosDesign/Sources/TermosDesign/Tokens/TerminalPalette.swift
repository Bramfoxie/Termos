import SwiftUI

/// The two built-in terminal palettes. Night follows dark appearance, Day follows light.
public struct TerminalPalette: Hashable, Sendable {
    public var name: String
    public var background: PrismRGBA
    public var foreground: PrismRGBA
    public var dim: PrismRGBA
    public var red: PrismRGBA
    public var green: PrismRGBA
    public var yellow: PrismRGBA
    public var blue: PrismRGBA
    public var magenta: PrismRGBA
    public var cyan: PrismRGBA
    public var selection: PrismRGBA

    public static func resolved(for appearance: PrismAppearance) -> TerminalPalette {
        TerminalPalette(
            name: appearance.isDark ? "Prism Night" : "Prism Day",
            background: PrismColorToken.terminalBackground.rgba(in: appearance),
            foreground: PrismColorToken.terminalForeground.rgba(in: appearance),
            dim: PrismColorToken.terminalDim.rgba(in: appearance),
            red: PrismColorToken.terminalRed.rgba(in: appearance),
            green: PrismColorToken.terminalGreen.rgba(in: appearance),
            yellow: PrismColorToken.terminalYellow.rgba(in: appearance),
            blue: PrismColorToken.terminalBlue.rgba(in: appearance),
            magenta: PrismColorToken.terminalMagenta.rgba(in: appearance),
            cyan: PrismColorToken.terminalCyan.rgba(in: appearance),
            selection: PrismColorToken.terminalSelection.rgba(in: appearance)
        )
    }

    public static let night = resolved(for: .dark)
    public static let day = resolved(for: .light)
}
