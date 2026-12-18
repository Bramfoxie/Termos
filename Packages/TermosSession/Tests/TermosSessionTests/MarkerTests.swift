import Foundation
import Testing
@testable import TermosSession
@testable import TermosTerminal

struct MarkerTests {
    @Test("The marker line is drawn in bright black, not with the dim attribute")
    func brightBlack() {
        let text = String(decoding: SessionMessages.line("Disconnected at 10:00:00"), as: UTF8.self)
        #expect(text.contains("\u{1B}[90m-- Disconnected at 10:00:00 --"))
        #expect(!text.contains("\u{1B}[2m"))
    }

    @Test("Bright black meets 4.5 to 1 on both app palette backgrounds")
    func contrast() {
        // Background and bright black of the Prism day and night palettes as
        // TermosApp builds them (dim mixed 20 percent toward the foreground).
        let palettes: [(background: UInt32, brightBlack: UInt32)] = [
            (0xFBF9F6, 0x5E5A68),
            (0x12101A, 0x9E9AAD),
        ]
        for palette in palettes {
            #expect(TerminalAnsiPalette.contrast(palette.brightBlack, palette.background) >= 4.5)
        }
    }
}
