import AppKit
import CryptoKit
import SwiftTerm
import Testing
@testable import TermosTerminal
@testable import TermosTerminalSupport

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
    var refusals: [TerminalRequestRefusal] = []
    var result = true
    var owningSession: TerminalSession?
    func confirmClipboardWrite(text: String) async -> Bool { previews.append(text); return result }
    func confirmPaste(text: String) async -> Bool { previews.append(text); return result }
    func confirmLinkOpen(url: URL) async -> Bool { previews.append(url.absoluteString); return result }
    func terminalRequestRefused(_ refusal: TerminalRequestRefusal) { refusals.append(refusal) }
}

@MainActor struct SecurityEnforcementTests {
    @Test func capturedPaste() async throws {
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
        try await until { io.sent.count == 4 }
        #expect(io.sent == Data("safe".utf8))
        board.value = "echo 1\necho 2\n"
        view.paste(view)
        session.paste("overlap\n")
        await session.approval?.value
        #expect(session.approval == nil)
        #expect(host.previews == ["echo 1\necho 2\n"])
        #expect(host.refusals == [.approvalPending(.paste)])
        try await until { io.sent.count == 18 }
        #expect(io.sent == Data("safeecho 1\necho 2\n".utf8))
        host.result = false
        session.paste("denied\n")
        await session.approval?.value
        #expect(io.sent == Data("safeecho 1\necho 2\n".utf8))
    }

    @Test func largePasteThroughSlowPTY() async throws {
        let size = 8 << 20
        let text = String(repeating: "foo🐱", count: size / 7) + String(repeating: "z", count: size % 7)
        var digest = SHA256()
        digest.update(data: Data("\u{1b}[200~".utf8))
        digest.update(data: Data(text.utf8))
        digest.update(data: Data("\u{1b}[201~K".utf8))
        let expected = digest.finalize().description.split(separator: " ").last!
        let io = try LocalProcessIO(executable: "/bin/sh", args: ["-c", #"""
            stty raw -echo
            printf '\033[?2004hREADY'
            exec /usr/bin/perl -MDigest::SHA -e '
                my $digest = Digest::SHA->new(256);
                my $remaining = $ARGV[0];
                while ($remaining) {
                    my $n = sysread(STDIN, my $chunk, $remaining < 8192 ? $remaining : 8192);
                    die "short input" unless $n;
                    $digest->add($chunk);
                    $remaining -= $n;
                    select undef, undef, undef, 0.0005;
                }
                print "\r\n", $digest->hexdigest, "\r\n";
            ' "$1"
            """#, "paste-test", String(size + 13)])
        let session = TerminalSession(io: io)
        defer { session.dispose() }
        try await until { await session.visibleRows.joined().contains("READY") }
        session.paste(text)
        session.terminalView.send(txt: "K")
        try await until { await !session.isRunning }
        #expect(session.visibleRows.joined().contains(expected))
        #expect(session.transportError == nil)
        #expect(io.channel.queue.sync { io.channel.peakPending } == terminalChunkLimit)
        #expect(io.channel.queue.sync { io.channel.blockedWrites } > 0)
    }

    @Test func oversizedPasteIsReported() {
        let io = ScriptIO()
        let host = Decisions()
        let session = TerminalSession(io: io, securityDelegate: host)
        defer { session.dispose() }
        session.paste(String(repeating: "x", count: (64 << 20) + 1))
        #expect(host.refusals == [.pasteTooLarge(maximumBytes: 64 << 20)])
        #expect(host.previews.isEmpty)
        #expect(io.sent.isEmpty)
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
        #expect(host.refusals == Array(repeating: .approvalPending(.link), count: targets.count))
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
        #expect(host.refusals == Array(repeating: .approvalPending(.clipboardWrite), count: 49))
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
        try await until { !io.sent.isEmpty }
        #expect(board.writes == ["abc"])
        #expect(board.reads == 0)
        #expect(io.sent == Data("\u{1b}[?5522;0$y".utf8))
    }

    @Test(arguments: [0, 1, 64])
    func clipboardSequenceLimits(overage: Int) async throws {
        let content = String(repeating: "x", count: (1 << 20) + overage)
        let encoded = Data(content.utf8).base64EncodedString()
        let sequence = Data("\u{1b}]52;c;\(encoded)\u{1b}\\done".utf8)
        let chunks = stride(from: 0, to: sequence.count, by: terminalChunkLimit).map { offset in
            sequence[offset..<min(offset + terminalChunkLimit, sequence.count)]
        }
        let host = Decisions()
        let session = TerminalSession(io: ScriptIO(chunks), securityDelegate: host)
        defer { session.dispose() }
        let board = TestBoard()
        session.terminalView.clipboard = board
        try await until { await !session.isRunning }
        await session.approval?.value
        #expect(session.visibleRows.joined().contains("done"))
        if overage == 0 {
            #expect(host.previews == [content])
            #expect(board.writes == [content])
        } else {
            #expect(host.previews.isEmpty)
            #expect(board.writes.isEmpty)
        }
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
