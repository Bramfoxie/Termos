import AppKit
import Testing
@testable import TermosTerminal

@MainActor
struct AppearanceApplyTests {
    @Test func zoomResetReturnsToConfiguredSize() {
        let session = TerminalSession(io: ScriptIO(), appearance: TerminalAppearance(fontSize: 16))
        defer { session.dispose() }
        let zoom = session.terminalView.fontSizeHandler
        zoom?(1)
        zoom?(1)
        #expect(session.appearance.fontSize == 18)
        zoom?(0)
        #expect(session.appearance.fontSize == 16)

        session.appearance = TerminalAppearance(fontSize: 20)
        zoom?(-1)
        zoom?(0)
        #expect(session.appearance.fontSize == 20)
    }

    @Test func zoomStaysInsideTheFontRange() {
        let session = TerminalSession(io: ScriptIO(), appearance: TerminalAppearance(fontSize: 31))
        defer { session.dispose() }
        let zoom = session.terminalView.fontSizeHandler
        zoom?(1)
        zoom?(1)
        #expect(session.appearance.fontSize == 32)
        session.appearance = TerminalAppearance(fontSize: 9)
        zoom?(-1)
        zoom?(-1)
        #expect(session.appearance.fontSize == 8)
    }

    @Test func backgroundOpacityLeavesTextOpaque() {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        let palette = session.appearance.palette
        #expect(session.terminalView.backgroundOpacity == 1)
        #expect(session.terminalView.layer?.backgroundColor?.alpha == 1)

        session.appearance.backgroundOpacity = 0.4
        let view = session.terminalView
        #expect(view.backgroundOpacity == 0.4)
        #expect(view.nativeBackgroundColor.alphaComponent == 0.4)
        #expect(view.nativeForegroundColor.alphaComponent == 1)
        #expect(view.caretColor.alphaComponent == 1)
        #expect(view.selectedTextBackgroundColor.alphaComponent == 1)
        #expect(view.nativeBackgroundColor.usingColorSpace(.sRGB)?.redComponent
            == palette.nsColors.background.usingColorSpace(.sRGB)?.redComponent)

        session.appearance.backgroundOpacity = 3
        #expect(view.backgroundOpacity == 1)
        session.appearance.backgroundOpacity = -1
        #expect(view.backgroundOpacity == 0)
    }

    @Test func translucentBackgroundKeepsTextReadable() async throws {
        let io = ScriptIO([Data("visible text".utf8)])
        let session = TerminalSession(
            io: io, appearance: TerminalAppearance(backgroundOpacity: 0.3))
        defer { session.dispose() }
        try await until { await !session.isRunning }
        #expect(session.visibleRows.joined().contains("visible text"))
    }
}
