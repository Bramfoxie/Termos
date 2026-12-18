import Foundation
import Testing
@testable import TermosTerminal

@Suite("Default palette")
struct PaletteTests {
    @Test("The default palette carries a full ANSI set")
    func ansiSet() {
        #expect(TerminalAnsiPalette.dracula.ansi.count == 16)
        #expect(Set(TerminalAnsiPalette.dracula.ansi).count > 8)
    }

    @Test("The default palette is dark")
    func lightAndDark() {
        #expect(!TerminalAnsiPalette.dracula.isLight)
    }

    @Test("Palettes copy by value")
    func valueSemantics() {
        var copy = TerminalAnsiPalette.dracula
        let original = copy
        copy = TerminalAnsiPalette(
            name: "Other", ansi: copy.ansi, foreground: copy.foreground,
            background: copy.background, cursor: copy.cursor, selection: copy.selection)
        #expect(copy != original)
        #expect(original == .dracula)
    }
}

@Suite("Appearance values")
struct AppearanceTests {
    @Test("Defaults match the product spec")
    func defaults() {
        let appearance = TerminalAppearance()
        #expect(appearance.fontSize == 13)
        #expect(appearance.palette == .dracula)
        #expect(appearance.cursor == .blinkingBlock)
        #expect(appearance.padding == 0)
        #expect(appearance.backgroundOpacity == 1)
    }

    @Test("Font size stays in 8 to 32")
    func fontRange() {
        #expect(TerminalAppearance(fontSize: 4).fontPointSize == 8)
        #expect(TerminalAppearance(fontSize: 40).fontPointSize == 32)
        #expect(TerminalAppearance(fontSize: 24).fontPointSize == 24)
        #expect(TerminalAppearance(fontSize: 14).fontPointSize == 14)
    }

    @Test("All cursor styles exist")
    func cursorStyles() {
        #expect(TerminalCursorStyle.allCases.count == 6)
    }
}

@MainActor
@Suite("Extended colors")
struct ExtendedColorTests {
    /// Asks the terminal for colors with OSC 4 and returns its replies, in order.
    private func query(_ indexes: [Int], palette: TerminalAnsiPalette) async throws -> [String] {
        let request = indexes.map { "\u{1b}]4;\($0);?\u{07}" }.joined()
        let io = ScriptIO([Data(request.utf8)])
        let session = TerminalSession(io: io, appearance: TerminalAppearance(palette: palette))
        defer { session.dispose() }
        try await until { String(decoding: io.sent, as: UTF8.self).components(separatedBy: "rgb:").count > indexes.count }
        return String(decoding: io.sent, as: UTF8.self).components(separatedBy: "\u{1b}]4;").dropFirst().map {
            String($0.prefix { $0 != "\u{1b}" && $0 != "\u{07}" })
        }
    }

    @Test(arguments: [TerminalAnsiPalette.dracula])
    func cubeAndGrayRampAreXterm(palette: TerminalAnsiPalette) async throws {
        let replies = try await query([1, 16, 21, 46, 196, 231, 232, 255], palette: palette)
        let red = palette.ansi[1]
        let hex = { (v: UInt32) -> String in String(format: "%04x", v * 257) }
        #expect(replies.first == "1;rgb:\(hex(red >> 16))/\(hex((red >> 8) & 0xFF))/\(hex(red & 0xFF))")
        #expect(Array(replies.dropFirst()) == [
            "16;rgb:0000/0000/0000", "21;rgb:0000/0000/ffff", "46;rgb:0000/ffff/0000", "196;rgb:ffff/0000/0000",
            "231;rgb:ffff/ffff/ffff", "232;rgb:0808/0808/0808", "255;rgb:eeee/eeee/eeee",
        ])
    }
}
