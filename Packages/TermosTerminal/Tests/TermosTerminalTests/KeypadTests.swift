import AppKit
import Testing
@testable import TermosTerminal

@MainActor
@Suite("Keypad")
struct KeypadTests {
    private static let keys: [(code: UInt16, text: String)] = [
        (82, "0"), (83, "1"), (84, "2"), (85, "3"), (86, "4"), (87, "5"), (88, "6"), (89, "7"), (91, "8"), (92, "9"),
        (65, "."), (75, "/"), (67, "*"), (78, "-"), (69, "+"), (81, "="), (76, "\u{3}"),
    ]
    private static let numLock: (code: UInt16, text: String) = (71, "\u{F739}")

    private func press(_ key: (code: UInt16, text: String), _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags.union(.numericPad), timestamp: 0, windowNumber: 0,
            context: nil, characters: key.text, charactersIgnoringModifiers: key.text, isARepeat: false, keyCode: key.code))
    }

    /// Presses `events` as the window would, after the program wrote `output`.
    private func sent(after output: String, _ events: [NSEvent]) async throws -> Data {
        let io = ScriptIO([Data(output.utf8)])
        let session = TerminalSession(io: io)
        defer { session.dispose() }
        let wrapper = TerminalView(session: session, wantsFocus: false)
        let coordinator = wrapper.makeCoordinator()
        defer { coordinator.detach() }
        wrapper.bind(PaddedContainer(frame: NSRect(x: 0, y: 0, width: 640, height: 400)), coordinator: coordinator)
        try await until { await !session.isRunning }
        for event in events where !coordinator.route(event, responder: session.terminalView) {
            session.terminalView.keyDown(with: event)
        }
        session.terminalView.send(txt: "|")
        try await until { io.sent.last == UInt8(ascii: "|") }
        return io.sent.dropLast()
    }

    @Test(arguments: ["", "\u{1B}[?1h\u{1B}="])
    func typesItsCharactersInBothKeypadModes(output: String) async throws {
        let events = try (Self.keys + [Self.numLock]).map { try press($0) }
        #expect(try await sent(after: output, events) == Data("0123456789./*-+=\r".utf8))
    }

    @Test func commandZoomsFromTheKeypad() throws {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        let wrapper = TerminalView(session: session, wantsFocus: false)
        let coordinator = wrapper.makeCoordinator()
        defer { coordinator.detach() }
        wrapper.bind(PaddedContainer(frame: NSRect(x: 0, y: 0, width: 640, height: 400)), coordinator: coordinator)
        var actions: [TerminalZoomAction] = []
        session.onZoomRequest = { actions.append($0) }
        for key in [(69, "+"), (81, "="), (78, "-"), (82, "0")].map({ (code: UInt16($0.0), text: $0.1) }) {
            #expect(coordinator.route(try press(key, .command), responder: session.terminalView))
        }
        #expect(actions == [.zoomIn, .zoomIn, .zoomOut, .reset])
    }

    @Test func theKittyProtocolStillReportsTheKeypad() async throws {
        let bytes = try await sent(after: "\u{1B}[>8u", [try press((87, "5"))])
        #expect(bytes.starts(with: Data("\u{1B}[57404".utf8)))
    }
}
