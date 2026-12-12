import Foundation
import Testing
@testable import TermosTerminal

@Suite("Clipboard write policy")
struct ClipboardPolicyTests {
    @Test("Default asks")
    func defaultAsks() {
        #expect(TerminalSecurityPolicy().clipboardWrite == .ask)
        #expect(TerminalSecurityPolicy().clipboardWriteApproval() == .needsApproval)
    }

    @Test("Each rule maps to its approval")
    func rules() {
        var policy = TerminalSecurityPolicy()
        policy.clipboardWrite = .allow
        #expect(policy.clipboardWriteApproval() == .allowed)
        policy.clipboardWrite = .deny
        #expect(policy.clipboardWriteApproval() == .denied)
        policy.clipboardWrite = .ask
        #expect(policy.clipboardWriteApproval() == .needsApproval)
    }
}

@Suite("Link allowlist")
struct LinkPolicyTests {
    @Test("Allowlisted schemes open directly")
    func allowlisted() {
        let policy = TerminalSecurityPolicy()
        for link in ["https://example.com", "http://example.com/x", "ssh://host", "mailto:a@b.c"] {
            #expect(policy.linkApproval(for: link) == .allowed)
        }
    }

    @Test("Everything else asks, case-insensitively")
    func askForRest() {
        let policy = TerminalSecurityPolicy()
        for link in ["file:///etc/passwd", "myapp://open", "HTTPS://EXAMPLE.COM"] {
            let approval = policy.linkApproval(for: link)
            if link.hasPrefix("HTTPS") {
                #expect(approval == .allowed)
            } else {
                #expect(approval == .needsApproval)
            }
        }
    }

    @Test("Script and data URLs never open")
    func deniedSchemes() {
        let policy = TerminalSecurityPolicy()
        for link in [
            "javascript:alert(1)",
            "JAVASCRIPT:alert(1)",
            "data:text/html,<h1>hi</h1>",
            "vbscript:msgbox(1)",
        ] {
            #expect(policy.linkApproval(for: link) == .denied)
        }
    }

    @Test("Empty and unparseable links ask")
    func unparseable() {
        let policy = TerminalSecurityPolicy()
        #expect(policy.linkApproval(for: "") == .needsApproval)
        #expect(policy.linkApproval(for: "not a url at all ?") == .needsApproval)
    }
}

@Suite("Paste confirmation")
struct PastePolicyTests {
    @Test("Multiline pastes need confirmation")
    func multiline() {
        let policy = TerminalSecurityPolicy()
        #expect(policy.pasteNeedsConfirmation("ls\n"))
        #expect(policy.pasteNeedsConfirmation("a\nb"))
        #expect(policy.pasteNeedsConfirmation("a\rb"))
    }

    @Test("Single lines pass, tabs are benign")
    func benign() {
        let policy = TerminalSecurityPolicy()
        #expect(!policy.pasteNeedsConfirmation("ls -la"))
        #expect(!policy.pasteNeedsConfirmation("a\tb"))
        #expect(!policy.pasteNeedsConfirmation(""))
    }

    @Test("Control characters need confirmation")
    func controls() {
        let policy = TerminalSecurityPolicy()
        #expect(policy.pasteNeedsConfirmation("a\u{1B}b"))
        #expect(policy.pasteNeedsConfirmation("a\u{7F}b"))
    }

    @Test("Opting out disables confirmation")
    func optOut() {
        var policy = TerminalSecurityPolicy()
        policy.confirmMultilinePaste = false
        #expect(!policy.pasteNeedsConfirmation("a\nb"))
    }
}

struct ParserLimitTests {
    @Test func decoderLimits() {
        let options = ParserLimits.options(history: .max)
        #expect(options.maximumOscBytes == 65536)
        #expect(options.kittyGraphics.storageLimitBytesPerScreen == 0)
        #expect(options.inlineImages.maximumDecodedBytes == 0)
        #expect(options.scrollback == 100_000)
        let filter = GraphicsFilter()
        let input = Array("\u{1b}Pq~\u{1b}\\\u{1b}_Gi=1;AAAA\u{1b}\\АЯ".utf8)
        let output = input.flatMap { filter.filter(Data([$0])) }
        #expect(output == Array("\u{1b}Xq~\u{1b}\\\u{1b}XGi=1;AAAA\u{1b}\\АЯ".utf8))
        #expect(filter.filter(Data([144, 159])) == [152, 152])
    }

    @MainActor @Test func historyAcrossTabs() {
        let first = TerminalSession(io: ScriptIO())
        defer { first.dispose() }
        #expect(first.historyLimit == 10_000)
        let second = TerminalSession(io: ScriptIO(), scrollbackLimit: .max)
        defer { second.dispose() }
        #expect(first.historyLimit == 10_000)
        #expect(second.historyLimit == 100_000)
        first.setScrollbackLimit(.max)
        second.setScrollbackLimit(-1)
        #expect(first.historyLimit == 100_000)
        #expect(second.historyLimit == 0)
    }

    @MainActor @Test func defaultHistoryRetainsTenThousandRows() async throws {
        let chunks = (0..<11).map { index in
            Data((0..<1000).map { "row-\(index * 1000 + $0)\r\n" }.joined().utf8)
        }
        let session = TerminalSession(io: ScriptIO(chunks))
        defer { session.dispose() }
        try await until { await !session.isRunning }
        let view = session.terminalView
        let other = TerminalSession(io: ScriptIO(), scrollbackLimit: 100_000)
        defer { other.dispose() }
        let rows = try #require(view.terminalContentSnapshot(region: .all, buffer: .normal)?.rows)
        #expect(rows.count == 10_000 + session.dimensions.rows)
        #expect(rows.first?.text.hasPrefix("row-\(11001 - rows.count)") == true)
        session.setScrollbackLimit(5000)
        let trimmed = view.terminalContentSnapshot(region: .all, buffer: .normal)
        #expect(trimmed?.rows.count == 5000 + session.dimensions.rows)
    }

    @MainActor @Test func viewSize() {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        let view = session.terminalView
        view.setFrameSize(CGSize(width: 99999, height: 99999))
        #expect(view.frame.width <= 2048 && view.frame.height <= 1200)
    }

    @MainActor @Test func runningParser() async throws {
        let oversized = "\u{1b}]0;" + String(repeating: "x", count: 65536) + "\u{7}"
        let payload = oversized + "\u{1b}Pq~\u{1b}\\\u{1b}_Gi=1,a=q;AAAA\u{1b}\\done"
        let data = Data(payload.utf8)
        let io = ScriptIO([data.prefix(65536), data.dropFirst(65536)])
        let session = TerminalSession(io: io)
        defer { session.dispose() }
        session.policy = TerminalSecurityPolicy()
        try await until { await !session.isRunning }
        #expect(session.title.isEmpty)
        #expect(session.visibleRows.joined().contains("done"))
        #expect(io.sent.isEmpty)
    }
}
