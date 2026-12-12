import AppKit
import Foundation
import Testing
@testable import TermosTerminal

/// Records every security dialog the session asks for.
private final class RecordingDelegate: TerminalSecurityDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var pastes: [String] = []
    private(set) var links: [URL] = []
    private(set) var clipboards: [String] = []
    var approveAll = true

    func confirmPaste(text: String) async -> Bool {
        lock.withLock { pastes.append(text) }
        return approveAll
    }

    func confirmLinkOpen(url: URL) async -> Bool {
        lock.withLock { links.append(url) }
        return approveAll
    }

    func confirmClipboardWrite(text: String) async -> Bool {
        lock.withLock { clipboards.append(text) }
        return approveAll
    }
}

private actor ByteLog {
    private(set) var bytes = Data()

    func add(_ batch: Data) {
        bytes.append(batch)
    }

    var text: String {
        String(data: bytes, encoding: .utf8) ?? ""
    }
}

private func withPasteboard(_ string: String?, _ body: () async -> Void) async {
    let board = NSPasteboard.general
    let saved = board.string(forType: .string)
    board.clearContents()
    if let string {
        board.setString(string, forType: .string)
    }
    defer {
        board.clearContents()
        if let saved {
            board.setString(saved, forType: .string)
        }
    }
    await body()
}

@Suite("Security enforcement", .serialized)
struct SecurityEnforcementTests {
    @Test("Without a delegate, clipboard asks are denied")
    func noDelegateDeniesClipboard() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let session = await MainActor.run { TerminalSession(io: io) }
        defer { io.close() }
        await withPasteboard("sentinel-clipboard") {
            await MainActor.run {
                session.clipboardCopy(source: session.terminalView, content: Data("server-secret".utf8))
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            #expect(NSPasteboard.general.string(forType: .string) == "sentinel-clipboard")
        }
        await MainActor.run { session.stop() }
    }

    @Test("Without a delegate, risky pastes are swallowed")
    func noDelegateDeniesPaste() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let log = ByteLog()
        let session = await MainActor.run {
            TerminalSession(io: io, byteTap: { batch in Task { await log.add(batch) } })
        }
        defer { io.close() }
        await withPasteboard("echo DENIED-PASTE\n") {
            await MainActor.run { session.terminalView.paste(session.terminalView) }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let output = await log.text
            #expect(!output.contains("DENIED-PASTE"))
        }
        await MainActor.run { session.stop() }
    }

    @Test("A script URL never reaches the delegate")
    func scriptLinkDenied() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let delegate = RecordingDelegate()
        let session = await MainActor.run {
            TerminalSession(io: io, securityDelegate: delegate)
        }
        defer { io.close() }
        await MainActor.run {
            session.requestOpenLink(source: session.terminalView, link: "javascript:alert(1)", params: [:])
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(delegate.links.isEmpty)
        await MainActor.run { session.stop() }
    }

    @Test("An approved paste sends the exact previewed bytes")
    func pasteExactBytes() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let log = ByteLog()
        let delegate = RecordingDelegate()
        let session = await MainActor.run {
            TerminalSession(io: io, securityDelegate: delegate, byteTap: { batch in Task { await log.add(batch) } })
        }
        defer { io.close() }
        await withPasteboard("echo EXACT-PASTE-1\n") {
            await MainActor.run { session.terminalView.paste(session.terminalView) }
            let deadline = Date().addingTimeInterval(10)
            while await !log.text.contains("EXACT-PASTE-1"), Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let output = await log.text
            #expect(output.contains("EXACT-PASTE-1"))
        }
        await MainActor.run { session.stop() }
    }

    @Test("A pasteboard changed mid-dialog denies instead of sending new bytes")
    func pasteChangedBoardDenied() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let log = ByteLog()
        let delegate = RecordingDelegate()
        let session = await MainActor.run {
            TerminalSession(io: io, securityDelegate: delegate, byteTap: { batch in Task { await log.add(batch) } })
        }
        defer { io.close() }
        await withPasteboard("echo APPROVED-PASTE\n") {
            // The approval commits asynchronously; replacing the board first
            // simulates a copy (or a hostile OSC 52 write) racing the dialog.
            // The old code re-read the board and sent the new bytes.
            await MainActor.run {
                session.terminalView.paste(session.terminalView)
                let board = NSPasteboard.general
                board.clearContents()
                board.setString("echo EVIL-PASTE\n", forType: .string)
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let output = await log.text
            #expect(!output.contains("EVIL-PASTE"))
            #expect(!output.contains("APPROVED-PASTE"))
        }
        await MainActor.run { session.stop() }
    }

    @Test("Disposal detaches the view and clears callbacks")
    func disposeDetaches() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let session = await MainActor.run { TerminalSession(io: io) }
        await MainActor.run {
            session.onUpdate = {}
            session.onDropURLs = { _ in }
            session.dispose()
            #expect(session.terminalView.terminalDelegate == nil)
            #expect(session.terminalView.pasteGate == nil)
            #expect(session.terminalView.dropHandler == nil)
        }
        io.close()
    }

    @Test("An oversized clipboard write never reaches the delegate")
    func oversizedClipboardDenied() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let delegate = RecordingDelegate()
        let session = await MainActor.run {
            TerminalSession(io: io, securityDelegate: delegate)
        }
        defer { io.close() }
        let big = Data(repeating: 0x41, count: 2 * 1024 * 1024)
        await MainActor.run {
            session.clipboardCopy(source: session.terminalView, content: big)
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(delegate.clipboards.isEmpty)
        await MainActor.run { session.stop() }
    }

    @Test("A hidden session flags unseen output from feeds")
    func hiddenFeedMarksUnseen() async throws {
        let io = try LocalProcessIO(executable: "/bin/echo", args: ["unseen-marker-7"])
        let session = await MainActor.run { TerminalSession(io: io) }
        defer { io.close() }
        await MainActor.run { session.setViewVisible(false) }
        let deadline = Date().addingTimeInterval(10)
        while await MainActor.run(body: { !session.hasUnseenOutput }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let flagged = await MainActor.run { session.hasUnseenOutput }
        #expect(flagged)
        await MainActor.run { session.setViewVisible(true) }
        let cleared = await MainActor.run { session.hasUnseenOutput }
        #expect(!cleared)
        await MainActor.run { session.stop() }
    }
}
