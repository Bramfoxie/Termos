import Foundation
import Testing
@testable import TermosTerminal

@MainActor
struct EditingTests {
    private func session(showing text: String) async throws -> (TerminalSession, ScriptIO) {
        let io = ScriptIO([Data(text.utf8)])
        let session = TerminalSession(io: io)
        try await until { await session.visibleRows.joined().contains(text) }
        return (session, io)
    }

    @Test func selectionStateFollowsTheView() async throws {
        let (session, _) = try await session(showing: "hello world")
        defer { session.dispose() }
        #expect(!session.hasSelection)
        #expect(session.selectedText == nil)

        session.terminalView.selectAll()
        try await until { await session.hasSelection }
        #expect(session.selectedText?.contains("hello world") == true)

        session.terminalView.selectNone()
        try await until { await !session.hasSelection }
        #expect(session.selectedText == nil)
    }

    @Test func selectAllAndClearSelection() async throws {
        let (session, _) = try await session(showing: "abc")
        defer { session.dispose() }
        session.selectAll()
        #expect(session.hasSelection)
        session.clearSelection()
        #expect(!session.hasSelection)
    }

    @Test func copyWritesTheSelectionToTheClipboard() async throws {
        let (session, _) = try await session(showing: "copy me")
        defer { session.dispose() }
        let board = TestBoard()
        session.terminalView.clipboard = board
        session.copySelection()
        #expect(board.writes.isEmpty)
        session.selectAll()
        session.copySelection()
        #expect(board.writes.count == 1)
        #expect(board.writes.first?.contains("copy me") == true)
    }

    @Test func pasteSendsTheClipboardText() async throws {
        let io = ScriptIO()
        let session = TerminalSession(io: io)
        defer { session.dispose() }
        let board = TestBoard()
        board.value = "from clipboard"
        session.terminalView.clipboard = board
        session.pasteFromClipboard()
        try await until { io.sent == Data("from clipboard".utf8) }
    }

    @Test func clearBufferErasesScreenAndScrollback() async throws {
        let (session, io) = try await session(showing: "stale output")
        defer { session.dispose() }
        session.clearBuffer()
        try await until { await session.visibleRows.joined().trimmingCharacters(in: .whitespaces).isEmpty }
        #expect(io.sent.isEmpty)
    }
}
