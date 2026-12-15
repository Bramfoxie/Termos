import AppKit
import Testing
@testable import TermosTerminal

@MainActor
private func within(_ seconds: Double = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@MainActor
@Suite("Prompt hooks")
struct PromptHookTests {
    private func tab(_ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
    }

    private func hosted(_ session: TerminalSession) -> (TerminalView.Coordinator, PaddedContainer) {
        let wrapper = TerminalView(session: session, wantsFocus: false)
        let coordinator = wrapper.makeCoordinator()
        let box = PaddedContainer(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        wrapper.bind(box, coordinator: coordinator)
        return (coordinator, box)
    }

    @Test func settlesOnlyAfterTheDelayFollowingTheLastUpdate() async throws {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        let delay = Duration.milliseconds(200)
        session.settleDelay = delay
        var lastUpdate = ContinuousClock.now
        var quiet: [Bool] = []
        session.onSettled = { quiet.append(ContinuousClock.now - lastUpdate >= delay) }
        for _ in 0..<15 {
            session.noteUpdate()
            lastUpdate = .now
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await within { !quiet.isEmpty })
        session.noteUpdate()
        lastUpdate = .now
        #expect(await within { quiet.count >= 2 })
        #expect(!quiet.contains(false))
    }

    @Test func aSessionWithoutAnObserverSchedulesNothing() async throws {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        session.noteUpdate()
        #expect(session.settleTask == nil)
    }

    @Test func disposalCancelsAPendingSettle() async throws {
        let session = TerminalSession(io: ScriptIO())
        var settled = 0
        session.onSettled = { settled += 1 }
        session.noteUpdate()
        session.dispose()
        try await Task.sleep(for: .milliseconds(300))
        #expect(settled == 0)
    }

    @Test func typingAndPastingAreUserInputButOutputIsNot() async throws {
        let io = ScriptIO([Data("output".utf8)])
        let session = TerminalSession(io: io)
        defer { session.dispose() }
        var inputs = 0
        session.onUserInput = { inputs += 1 }
        try await until { await !session.isRunning }
        #expect(inputs == 0)
        session.terminalView.send(txt: "a")
        #expect(await within { inputs == 1 })
        session.paste("pasted")
        #expect(await within { inputs == 2 })
    }

    @Test func tabGoesToTheHostFirstAndStopsWhenTheHostTakesIt() throws {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        let (coordinator, _) = hosted(session)
        defer { coordinator.detach() }
        var asked = 0
        var take = true
        session.onTab = { asked += 1; return take }
        #expect(coordinator.route(try tab(), responder: session.terminalView))
        take = false
        #expect(!coordinator.route(try tab(), responder: session.terminalView))
        #expect(asked == 2)
    }

    @Test func tabWithoutAHostHandlerGoesToTheShell() throws {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        let (coordinator, _) = hosted(session)
        defer { coordinator.detach() }
        #expect(!coordinator.route(try tab(), responder: session.terminalView))
    }

    @Test func tabWithAModifierOrInTheFindFieldIsNotOffered() throws {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        let (coordinator, _) = hosted(session)
        defer { coordinator.detach() }
        var asked = 0
        session.onTab = { asked += 1; return true }
        #expect(!coordinator.route(try tab(.shift), responder: session.terminalView))
        #expect(!coordinator.route(try tab(.option), responder: session.terminalView))
        #expect(!coordinator.route(try tab(.control), responder: session.terminalView))
        let field = NSTextView()
        session.terminalView.addSubview(field)
        #expect(!coordinator.route(try tab(), responder: field))
        #expect(asked == 0)
    }
}
