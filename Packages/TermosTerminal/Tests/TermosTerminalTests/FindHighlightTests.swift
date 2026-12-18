import AppKit
import Foundation
import Testing
@testable import TermosTerminal

/// Euclidean RGB distance: a yellow tint on white differs in hue more than in luminance.
private func distance(_ a: TerminalHexColor, _ b: TerminalHexColor) -> Double {
    let channels = [16, 8, 0].map { shift -> Double in
        Double(Int((a >> shift) & 0xFF) - Int((b >> shift) & 0xFF))
    }
    return channels.map { $0 * $0 }.reduce(0, +).squareRoot()
}

@Suite("Find highlights")
struct FindHighlightTests {
    @Test(arguments: [TerminalAnsiPalette.dracula])
    func matchesReadAndStandOut(palette: TerminalAnsiPalette) {
        let contrast = TerminalAnsiPalette.contrast
        #expect(contrast(palette.currentMatchText, palette.currentMatch) >= 6)
        #expect(contrast(palette.searchMatchText, palette.searchMatch) >= 4.5)
        #expect(contrast(palette.selectionText, palette.selection) >= 4.5)
        #expect(contrast(palette.currentMatch, palette.searchMatch) >= 1.8)
        #expect(contrast(palette.currentMatch, palette.background) >= 1.8)
        #expect(distance(palette.searchMatch, palette.background) >= 70)
        #expect(distance(palette.searchMatch, palette.selection) >= 50)
    }

    @Test func mixBlendsEachChannel() {
        #expect(TerminalAnsiPalette.mix(0xFFFFFF, into: 0x000000, amount: 0.5) == 0x808080)
        #expect(TerminalAnsiPalette.mix(0xF5A524, into: 0x102030, amount: 0) == 0x102030)
        #expect(TerminalAnsiPalette.mix(0xF5A524, into: 0x102030, amount: 1) == 0xF5A524)
    }

    @Test func readableKeepsThePaletteTextWhenItReads() {
        #expect(TerminalAnsiPalette.readable(0xFFFFFF, on: 0x000000) == 0xFFFFFF)
        #expect(TerminalAnsiPalette.readable(0x777777, on: 0x888888) == 0x17151E)
        #expect(TerminalAnsiPalette.readable(0x777777, on: 0x333333) == 0xF4F2F8)
        #expect(abs(TerminalAnsiPalette.contrast(0x000000, 0xFFFFFF) - 21) < 0.01)
    }

    @MainActor
    @Test func currentMatchTakesTheSelectionWhileSearching() async throws {
        let palette = TerminalAnsiPalette.dracula
        let io = ScriptIO([Data("alpha beta alpha".utf8)])
        let session = TerminalSession(io: io, appearance: TerminalAppearance(palette: palette))
        defer { session.dispose() }
        try await until { await session.visibleRows.joined().contains("alpha beta alpha") }
        let view = session.terminalView
        #expect(view.highlightsAllSearchMatches)
        #expect(view.searchMatchBackgroundColor == NSColor(hex: palette.searchMatch))
        #expect(view.selectedTextBackgroundColor == NSColor(hex: palette.selection))
        #expect(view.selectedTextForegroundColor == NSColor(hex: palette.selectionText))

        #expect(session.findNext("alpha"))
        #expect(view.selectedTextBackgroundColor == NSColor(hex: palette.currentMatch))
        #expect(view.selectedTextForegroundColor == NSColor(hex: palette.currentMatchText))

        session.appearance.fontSize += 1
        #expect(view.selectedTextBackgroundColor == NSColor(hex: palette.currentMatch))

        session.clearSearch()
        #expect(view.selectedTextBackgroundColor == NSColor(hex: palette.selection))
        #expect(view.selectedTextForegroundColor == NSColor(hex: palette.selectionText))
    }
}
