import Foundation
import Testing
@testable import TermosTerminal

private final class FlakyIO: TerminalIO, @unchecked Sendable {
    private let lock = NSLock()
    private var failing = true
    private var written = Data()
    var sent: Data { lock.withLock { written } }
    func setFailing(_ value: Bool) { lock.withLock { failing = value } }

    func read() async throws -> Data? {
        try await Task.sleep(for: .seconds(3600))
        return nil
    }

    func write(_ data: Data) async throws {
        try lock.withLock {
            if failing { throw TerminalIOError.transport("write failed") }
            written.append(data)
        }
    }

    func resize(cols: Int, rows: Int) {}
    func close() {}
}

@MainActor private final class InputWatcher: TerminalSecurityDelegate {
    var failures: [any Error] = []
    func confirmClipboardWrite(text: String) async -> Bool { false }
    func confirmLinkOpen(url: URL) async -> Bool { false }
    func confirmPaste(text: String) async -> Bool { false }
    func terminalInputFailed(_ error: any Error) { failures.append(error) }
}

@MainActor
struct InputFailureTests {
    @Test func failedWriteIsReportedAndInputResumes() async throws {
        let io = FlakyIO()
        let watcher = InputWatcher()
        let session = TerminalSession(io: io, securityDelegate: watcher)
        defer { session.dispose() }

        session.terminalView.send(txt: "lost")
        try await until { await !watcher.failures.isEmpty }
        #expect(watcher.failures.first as? TerminalIOError == .transport("write failed"))
        #expect(session.inputError as? TerminalIOError == .transport("write failed"))
        #expect(session.transportError == nil)
        #expect(io.sent.isEmpty)

        io.setFailing(false)
        session.terminalView.send(txt: "kept")
        try await until { io.sent == Data("kept".utf8) }
        try await until { await session.inputError == nil }
        session.paste("pasted")
        try await until { io.sent == Data("keptpasted".utf8) }
    }

    @Test func failedPasteDoesNotBlockLaterInput() async throws {
        let io = FlakyIO()
        let watcher = InputWatcher()
        let session = TerminalSession(io: io, securityDelegate: watcher)
        defer { session.dispose() }

        session.paste("first")
        try await until { await !watcher.failures.isEmpty }
        io.setFailing(false)
        session.paste("second")
        try await until { io.sent == Data("second".utf8) }
    }
}
