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
}
