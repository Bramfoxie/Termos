import AppKit
import Testing
@testable import TermosTerminal

@MainActor
@Suite("Cursor line")
struct CursorLineTests {
    private func session(_ chunks: [String], cols: Int = 80, rows: Int = 10) async throws -> TerminalSession {
        let io = ScriptIO(chunks.map { Data($0.utf8) })
        let session = TerminalSession(io: io)
        session.resizeProbe(cols: cols, rows: rows)
        try await until { await !session.isRunning }
        return session
    }

    @Test func plainPromptWithoutItsTrailingSpace() async throws {
        let session = try await session(["$ ls\r\nfile\r\n[sudo] password for tester: "])
        defer { session.dispose() }
        #expect(session.cursorLine()?.text == "[sudo] password for tester:")
    }

    @Test func colourCodesAndSplitChunksAreNotPartOfTheText() async throws {
        let session = try await session(["\u{1b}[1;3", "1m[sudo]\u{1b}[0m pass", "word for \u{1b}[4mx\u{1b}[m", ": "])
        defer { session.dispose() }
        #expect(session.cursorLine()?.text == "[sudo] password for x:")
    }

    @Test func textRightOfTheCursorIsNotPartOfTheLine() async throws {
        let session = try await session(["[sudo] password for x: \u{1b}7other pane\u{1b}8"])
        defer { session.dispose() }
        #expect(session.cursorLine()?.text == "[sudo] password for x:")
    }

    @Test func wideCharactersKeepTheirText() async throws {
        let session = try await session(["[sudo] \u{7528}\u{6237} x\u{FF1A} "])
        defer { session.dispose() }
        #expect(session.cursorLine()?.text == "[sudo] \u{7528}\u{6237} x\u{FF1A}")
    }

    @Test func aWrappedPromptIsOneLine() async throws {
        let session = try await session(["[sudo] password for a-rather-long-name: "], cols: 20, rows: 6)
        defer { session.dispose() }
        #expect(session.cursorLine()?.text == "[sudo] password for a-rather-long-name:")
    }

    @Test func theRowNumberStaysWhileOutputWaitsAndMovesOnWithNewLines() async throws {
        let session = try await session(["one\r\n[sudo] password for x: "])
        defer { session.dispose() }
        let first = try #require(session.cursorLine())
        #expect(session.cursorLine() == first)
        let next = try await self.session(["one\r\n[sudo] password for x: \r\nSorry, try again.\r\n[sudo] password for x: "])
        defer { next.dispose() }
        #expect(try #require(next.cursorLine()).row == first.row + 2)
    }

    @Test func theRowNumberKeepsCountingWhenTheScreenScrolls() async throws {
        let lines = (1...30).map { "line \($0)\r\n" }.joined()
        let session = try await session([lines + "$ "], rows: 5)
        defer { session.dispose() }
        let line = try #require(session.cursorLine())
        #expect(line.text == "$")
        #expect(line.row >= 30)
    }

    @Test func theAlternateScreenHasACursorLine() async throws {
        let session = try await session(["\u{1b}[?1049h[sudo] password for x: "])
        defer { session.dispose() }
        #expect(session.cursorLine()?.text == "[sudo] password for x:")
    }

    @Test func aDisposedSessionHasNoCursorLine() async throws {
        let session = try await session(["x"])
        session.dispose()
        #expect(session.cursorLine() == nil)
    }
}
