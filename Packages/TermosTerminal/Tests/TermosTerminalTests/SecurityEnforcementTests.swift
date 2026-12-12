import AppKit
import SwiftTerm
import Testing
@testable import TermosTerminal

@MainActor final class TestBoard: TerminalClipboard {
    var value = "safe"
    var reads = 0
    var writes: [String] = []
    func read() -> String? {
        reads += 1
        defer { value = "substitute\n" }
        return value
    }
    func write(_ text: String) { writes.append(text) }
}

@MainActor final class Decisions: TerminalSecurityDelegate {
    var previews: [String] = []
    var result = true
    var owningSession: TerminalSession?
    func confirmClipboardWrite(text: String) async -> Bool { previews.append(text); return result }
    func confirmPaste(text: String) async -> Bool { previews.append(text); return result }
    func confirmLinkOpen(url: URL) async -> Bool { previews.append(url.absoluteString); return result }
}

@MainActor struct SecurityEnforcementTests {
    @Test func capturedPaste() async {
        let io = ScriptIO()
        let host = Decisions()
        let session = TerminalSession(io: io, securityDelegate: host)
        defer { session.dispose() }
        let board = TestBoard()
        let view = session.terminalView
        view.clipboard = board
        view.pasteText("unchecked\n")
        view.paste(view)
        #expect(board.reads == 1)
        #expect(io.sent == Data("safe".utf8))
        board.value = "echo 1\necho 2\n"
        view.paste(view)
        session.paste("overlap\n")
        await session.approval?.value
        #expect(session.approval == nil)
        #expect(host.previews == ["echo 1\necho 2\n"])
        #expect(io.sent == Data("safeecho 1\necho 2\n".utf8))
        host.result = false
        session.paste("denied\n")
        await session.approval?.value
        #expect(io.sent == Data("safeecho 1\necho 2\n".utf8))
    }

    @Test func checkedDestination() async {
        let host = Decisions()
        let session = TerminalSession(io: ScriptIO(), securityDelegate: host)
        defer { session.dispose() }
        let view = session.terminalView
        var opened: [String] = []
        session.checkedOpen = { opened.append($0.absoluteString) }
        func activate(_ link: String) {
            session.bridge.requestOpenLink(source: view, request: TerminalLinkRequest(
                link: link, params: [:], isExplicit: false))
        }
        let link = "https://example.org/%2F"
        session.bridge.requestOpenLink(source: view, link: link, params: [:])
        for denied in ["local.txt", "file:local.txt", "file:///bin/sh", "javascript:alert(1)", "unknown:foo"] {
            activate(denied)
        }
        #expect(session.approval == nil)
        #expect(opened.isEmpty)
        let targets = [link, "ssh://host", "sftp://host/%2F", "file:///var/tmp"]
        for target in targets {
            activate(target)
            activate("https://other.example")
            await session.approval?.value
        }
        #expect(host.previews == targets)
        #expect(opened == targets)
        host.result = false
        activate(link)
        await session.approval?.value
        #expect(opened == targets)
        host.result = true
        activate(link)
        let pending = session.approval
        session.dispose()
        await pending?.value
        #expect(opened == targets)
    }

    @Test func missingDelegate() {
        var policy = TerminalSecurityPolicy()
        policy.clipboardWrite = .allow
        let io = ScriptIO()
        let session = TerminalSession(io: io, policy: policy)
        defer { session.dispose() }
        let board = TestBoard()
        let view = session.terminalView
        view.clipboard = board
        session.checkedOpen = { _ in Issue.record("Unexpected open") }
        session.bridge.requestOpenLink(source: view, request: TerminalLinkRequest(
            link: "https://example.org", params: [:], isExplicit: true))
        session.bridge.clipboardCopy(source: view, content: Data("server".utf8))
        session.paste("unsafe\n")
        #expect(io.sent.isEmpty)
        #expect(board.writes.isEmpty)
        #expect(session.approval == nil)
    }

    @Test func clipboardBound() async {
        let host = Decisions()
        let session = TerminalSession(io: ScriptIO(), securityDelegate: host)
        defer { session.dispose() }
        let view = session.terminalView
        let board = TestBoard()
        view.clipboard = board
        session.bridge.clipboardCopy(source: view, content: Data(count: (1 << 20) + 1))
        #expect(session.approval == nil)
        for _ in 0..<50 {
            session.bridge.clipboardCopy(source: view, content: Data("approved".utf8))
        }
        await session.approval?.value
        #expect(board.writes == ["approved"])
        #expect(host.previews == ["approved"])
        #expect(session.approval == nil)
    }

    @Test func parserClipboard() async throws {
        let payload = "\u{1b}]52;c;?\u{7}\u{1b}]52;c;YWJj\u{7}\u{1b}[?5522$p"
        let io = ScriptIO([Data(payload.utf8)])
        let host = Decisions()
        let session = TerminalSession(io: io, securityDelegate: host)
        defer { session.dispose() }
        let board = TestBoard()
        session.terminalView.clipboard = board
        try await until { await !session.isRunning }
        try await until { await !board.writes.isEmpty }
        #expect(board.writes == ["abc"])
        #expect(board.reads == 0)
        #expect(io.sent == Data("\u{1b}[?5522;0$y".utf8))
    }

    @Test func kittyRequests() async throws {
        let payload = "\u{1b}]5522;type=read:id=r1;dGV4dC9wbGFpbg==\u{1b}\\"
            + "\u{1b}]5522;type=write:id=w1\u{1b}\\\u{1b}[?5522$p"
        let io = ScriptIO([Data(payload.utf8)])
        let host = Decisions()
        let session = TerminalSession(io: io, securityDelegate: host)
        defer { session.dispose() }
        let board = TestBoard()
        session.terminalView.clipboard = board
        try await until { io.sent.range(of: Data("5522;0$y".utf8)) != nil }
        let reply = String(decoding: io.sent, as: UTF8.self)
        #expect(reply.contains("type=read:status=ENOSYS:id=r1"))
        #expect(reply.contains("type=write:status=ENOSYS:id=w1"))
        #expect(board.reads == 0 && board.writes.isEmpty)
        #expect(host.previews.isEmpty)
    }

    @Test func rendererLifetime() async throws {
        let io = ScriptIO()
        var session: TerminalSession? = TerminalSession(io: io)
        weak var released = session
        let view = session!.terminalView
        let bridge = session!.bridge
        let host = Decisions()
        host.owningSession = session
        session!.securityDelegate = host
        var attempts = 0
        session!.shutdownRenderer = { view in
            attempts += 1
            return attempts > 1 && view.updateUiClosed()
        }
        session!.dispose()
        session!.dispose()
        let shutdown = try #require(session!.rendererShutdown)
        #expect(session!.securityDelegate == nil)
        #expect(view.terminalDelegate == nil)
        #expect(view.pasteGate == nil)
        #expect(view.dropHandler == nil)
        bridge.send(source: view, data: [1])
        session!.paste("late")
        #expect(io.sent.isEmpty)
        host.owningSession = nil
        session = nil
        await shutdown.value
        #expect(attempts == 2)
        #expect(released == nil)
    }

    @Test func publicBoundary() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TermosTerminal")
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            for line in source.split(separator: "\n") where line.contains("public ") {
                for token in ["SwiftTerm.", "TermosTerminalView", "TerminalViewDelegate", "pasteGate", "func kittyClipboard"] {
                    #expect(!line.contains(token))
                }
            }
        }
    }
}
