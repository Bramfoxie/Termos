import Foundation
import Testing
@testable import TermosTerminal

/// Output that arrives whenever the test sends it.
private final class LiveIO: TerminalIO, @unchecked Sendable {
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var iterator: AsyncStream<Data>.Iterator?

    init() {
        (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        iterator = stream.makeAsyncIterator()
    }

    func send(_ text: String) { continuation.yield(Data(text.utf8)) }

    func read() async throws -> Data? {
        var next = lock.withLock { iterator.take() }
        let data = await next?.next()
        lock.withLock { iterator = next }
        return data
    }

    func write(_ data: Data) async throws {}
    func resize(cols: Int, rows: Int) {}
    func close() { continuation.finish() }
}

@MainActor
@Suite("Viewport during output")
struct ViewportTests {
    /// Sends `count` numbered lines starting at `first`, then a title that marks the end.
    private func send(_ io: LiveIO, lines first: Int, count: Int, mark: String, to session: TerminalSession) async throws {
        let body = (first..<first + count).map { "line \($0)\r\n" }.joined()
        io.send(body + "\u{1B}]0;\(mark)\u{07}")
        try await until { await session.title == mark }
    }

    @Test func scrolledBackTextStaysPutWhileOutputArrives() async throws {
        let io = LiveIO()
        let session = TerminalSession(io: io, scrollbackLimit: 1_000)
        defer { session.dispose() }
        try await send(io, lines: 0, count: 200, mark: "a", to: session)
        #expect(session.visibleRows.joined().contains("line 199"))

        session.terminalView.scrollUp(lines: 50)
        let before = session.visibleRows
        #expect(!before.joined().contains("line 199"))

        try await send(io, lines: 200, count: 300, mark: "b", to: session)
        #expect(session.visibleRows == before)
    }

    @Test func aFullHistoryKeepsTheTextUntilItsTopLineLeaves() async throws {
        let io = LiveIO()
        let session = TerminalSession(io: io, scrollbackLimit: 100)
        defer { session.dispose() }
        try await send(io, lines: 0, count: 400, mark: "a", to: session)

        session.terminalView.scrollUp(lines: 60)
        let before = session.visibleRows
        try await send(io, lines: 400, count: 30, mark: "b", to: session)
        #expect(session.visibleRows == before)

        // Once the viewport is at the oldest line kept, every trimmed line has to leave the screen.
        session.terminalView.scrollTo(row: 0)
        let top = session.visibleRows
        try await send(io, lines: 430, count: 5, mark: "c", to: session)
        #expect(session.visibleRows != top)
        #expect(session.visibleRows.dropLast(5).elementsEqual(top.dropFirst(5)))
    }
}
