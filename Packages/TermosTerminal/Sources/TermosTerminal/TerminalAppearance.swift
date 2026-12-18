import CoreGraphics
import Foundation

/// How the terminal shows text, independent of any live view.
///
/// Assigning a new value to `TerminalSession.appearance` restyles the running
/// terminal without recreating its view or losing scrollback.
public struct TerminalAppearance: Sendable, Equatable, Hashable {
    /// Font family name, such as "SF Mono" or "JetBrains Mono NL". An empty
    /// name selects the system monospaced font.
    public var fontName: String
    public var fontSize: CGFloat
    public var palette: TerminalAnsiPalette
    public var cursor: TerminalCursorStyle
    /// Points of padding between the view edge and the grid.
    public var padding: CGFloat
    /// Opacity of the default background, 0 to 1. Text, the cursor, the
    /// selection and cells with an explicit background stay opaque. A value
    /// below 1 shows whatever the app draws behind the terminal.
    public var backgroundOpacity: CGFloat

    /// The font sizes the terminal can show, in points.
    public static let fontSizeRange: ClosedRange<CGFloat> = 8...32

    public init(
        fontName: String = "",
        fontSize: CGFloat = 13,
        palette: TerminalAnsiPalette = .dracula,
        cursor: TerminalCursorStyle = .blinkingBlock,
        padding: CGFloat = 0,
        backgroundOpacity: CGFloat = 1
    ) {
        self.fontName = fontName
        self.fontSize = fontSize
        self.palette = palette
        self.cursor = cursor
        self.padding = padding
        self.backgroundOpacity = backgroundOpacity
    }

    public var fontPointSize: CGFloat {
        min(max(fontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
    }
}

/// Cursor shapes the terminal can show.
public enum TerminalCursorStyle: Sendable, Equatable, Hashable, CaseIterable {
    case blinkingBlock
    case steadyBlock
    case blinkingUnderline
    case steadyUnderline
    case blinkingBar
    case steadyBar
}
