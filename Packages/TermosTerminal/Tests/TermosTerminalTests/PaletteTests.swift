import Testing
@testable import TermosTerminal

@Suite("Built-in palettes")
struct PaletteTests {
    @Test("Five palettes ship, exactly one light")
    func builtInSet() {
        #expect(TerminalPalette.builtIn.count == 5)
        #expect(Set(TerminalPalette.builtIn.map(\.name)).count == 5)
        #expect(TerminalPalette.builtIn.filter(\.isLight).count == 1)
    }

    @Test("Every palette carries a full ANSI set")
    func ansiSets() {
        for palette in TerminalPalette.builtIn {
            #expect(palette.ansi.count == 16)
            #expect(Set(palette.ansi).count > 8)
        }
    }

    @Test("Light palette is Solarized Light, dark ones are dark")
    func lightAndDark() {
        #expect(TerminalPalette.solarizedLight.isLight)
        for palette in [TerminalPalette.dracula, .solarizedDark, .nord, .gruvboxDark] {
            #expect(!palette.isLight)
        }
    }

    @Test("Palettes copy by value")
    func valueSemantics() {
        var copy = TerminalPalette.dracula
        let original = copy
        copy = .nord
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
