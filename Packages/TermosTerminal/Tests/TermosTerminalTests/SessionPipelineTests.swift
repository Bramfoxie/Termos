import Foundation
import Testing
@testable import TermosTerminal
@testable import TermosTerminalSupport

final class ScriptIO: TerminalIO, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data]
    private let error: TerminalIOError?
    private var writes = Data()
    private var closed = false
    var sent: Data { lock.withLock { writes } }
    var isClosed: Bool { lock.withLock { closed } }

    init(_ chunks: [Data] = [], error: TerminalIOError? = nil) {
        self.chunks = chunks
        self.error = error
    }

    func read() async throws -> Data? {
        try lock.withLock {
            if !chunks.isEmpty { return chunks.removeFirst() }
            if let error { throw error }
            return nil
        }
    }

    func write(_ data: Data) async throws { record(data) }

    func record(_ data: Data) { lock.withLock { writes.append(data) } }

    func resize(cols: Int, rows: Int) {}
    func close() { lock.withLock { closed = true } }
}

@Suite("Session pipeline")
struct SessionPipelineTests {
    @MainActor @Test func tapSeesOutput() async throws {
        let io = try LocalProcessIO(executable: "/bin/echo", args: ["pipeline-marker-1"])
        try await until { !io.isRunning }
        let tapped = ScriptIO()
        let session = TerminalSession(io: io, byteTap: { tapped.record($0) })
        defer { session.dispose() }
        try await until { await !session.isRunning }
        #expect(tapped.sent == Data("pipeline-marker-1\r\n".utf8))
        #expect(session.terminalView.visibleRowsText(0..<1).joined().contains("pipeline-marker-1"))
    }

    @MainActor @Test func transportFailure() async throws {
        let cause = TerminalIOError.transport("connection reset")
        let io = ScriptIO([Data("tail".utf8)], error: cause)
        let session = TerminalSession(io: io)
        defer { session.dispose() }
        try await until { await !session.isRunning }
        #expect(session.transportError as? TerminalIOError == cause)
        #expect(session.terminalView.visibleRowsText(0..<1).joined().contains("tail"))
    }

    @MainActor @Test func oversizeSource() async throws {
        let session = TerminalSession(io: ScriptIO([Data(count: terminalChunkLimit + 1)]))
        defer { session.dispose() }
        try await until { await !session.isRunning }
        #expect(session.transportError as? TerminalIOError == .oversizedChunk)
    }

    @MainActor @Test func outputEndKeepsTransport() async throws {
        let io = ScriptIO()
        let session = TerminalSession(io: io)
        try await until { await !session.isRunning }
        #expect(!io.isClosed)
        session.dispose()
        #expect(io.isClosed)
    }

    @Test("Title, directory and bell arrive through the delegate")
    func delegateState() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let counter = ByteCounter()
        let session = await MainActor.run {
            TerminalSession(io: io, byteTap: { batch in
                Task { await counter.add(batch.count) }
            })
        }
        try await io.write(Data("\u{1B}]0;some-title\u{07}\n".utf8))
        try await io.write(Data("\u{1B}]7;file:///tmp\u{07}\n".utf8))
        try await io.write(Data("\u{07}\n".utf8))
        let deadline = Date().addingTimeInterval(10)
        while await MainActor.run(body: { session.title != "some-title" || session.currentDirectory == nil || session.bellCount == 0 }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let title = await MainActor.run { session.title }
        let directory = await MainActor.run { session.currentDirectory }
        let bells = await MainActor.run { session.bellCount }
        await MainActor.run { session.stop() }
        #expect(title == "some-title")
        #expect(directory == "/tmp")
        #expect(bells >= 1)
    }

    @Test("Appearance applies live without recreating the view")
    func appearanceLiveUpdate() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let session = await MainActor.run { TerminalSession(io: io) }
        let view = await MainActor.run { session.terminalView }
        let before = await MainActor.run { session.terminalView.font.pointSize }
        await MainActor.run {
            var appearance = session.appearance
            appearance.fontSize = 18
            appearance.palette = TerminalAnsiPalette(
                name: "Light", ansi: TerminalAnsiPalette.dracula.ansi, foreground: 0x657B83,
                background: 0xFDF6E3, cursor: 0x586E75, selection: 0xEEE8D5)
            session.appearance = appearance
        }
        let sameView = await MainActor.run { session.terminalView === view }
        let after = await MainActor.run { session.terminalView.font.pointSize }
        await MainActor.run { session.stop() }
        #expect(sameView)
        #expect(after == 18)
        #expect(before != after)
    }

    @Test("Font shortcuts and drops reach the app")
    func viewCallbacks() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let session = await MainActor.run { TerminalSession(io: io) }
        let baseSize = await MainActor.run { session.appearance.fontSize }
        await MainActor.run { session.terminalView.fontSizeHandler?(1) }
        let grown = await MainActor.run { session.appearance.fontSize }
        await MainActor.run { session.terminalView.fontSizeHandler?(0) }
        let reset = await MainActor.run { session.appearance.fontSize }
        let dropped = LockedBox<[URL]>([])
        await MainActor.run {
            session.onDropURLs = { urls in
                dropped.set(urls)
            }
            session.terminalView.dropHandler?([URL(fileURLWithPath: "/tmp/x.txt")])
        }
        await MainActor.run { session.stop() }
        #expect(grown == min(max(baseSize + 1, 9), 22))
        #expect(reset == 13)
        #expect(dropped.get().count == 1)
    }

    @MainActor @Test func scrollbackLimit() async throws {
        let text = (0..<300).map { "row-\($0)" }.joined(separator: "\r\n")
        let session = TerminalSession(io: ScriptIO([Data(text.utf8)]), scrollbackLimit: 100)
        defer { session.dispose() }
        try await until { await !session.isRunning }
        let view = session.terminalView
        let rows = try #require(view.terminalContentSnapshot(region: .all, buffer: .normal)?.rows)
        #expect(rows.count == 100 + view.terminalDimensions.rows)
        #expect(rows.first?.text.hasPrefix("row-\(300 - rows.count)") == true)
        #expect(rows.last?.text.hasPrefix("row-299") == true)
    }
}

private actor ByteCounter {
    private(set) var total = 0

    func add(_ n: Int) {
        total += n
    }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func set(_ value: Value) {
        lock.withLock { self.value = value }
    }

    func get() -> Value {
        lock.withLock { value }
    }
}
