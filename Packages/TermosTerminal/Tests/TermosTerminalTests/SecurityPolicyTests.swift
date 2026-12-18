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
    @Test("Allowlisted schemes require approval")
    func allowlisted() {
        let policy = TerminalSecurityPolicy()
        for link in [
            "HTTPS://EXAMPLE.COM", "http://example.com/x", "ssh://host", "sftp://host/path",
            "mailto:a@b.c", "file:///private/tmp",
        ] {
            #expect(policy.linkApproval(for: link) == .needsApproval)
        }
    }

    @Test("The host can narrow the allowlist")
    func hostRules() {
        var policy = TerminalSecurityPolicy()
        policy.allowedLinkSchemes = ["https", "myapp"]
        #expect(policy.linkApproval(for: "http://example.com") == .denied)
        #expect(policy.linkApproval(for: "myapp://open") == .denied)
        #expect(policy.linkApproval(for: "HTTPS://EXAMPLE.COM") == .needsApproval)
        policy.deniedLinkSchemes = ["https"]
        #expect(policy.linkApproval(for: "HTTPS://EXAMPLE.COM") == .denied)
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

    @Test("Empty, unparseable and relative links are denied")
    func unparseable() {
        let policy = TerminalSecurityPolicy()
        for link in ["", "not a url at all ?", "local.txt", "file:local.txt", "file:%2Fprivate/tmp"] {
            #expect(policy.linkApproval(for: link) == .denied)
        }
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

    @Test("Hidden characters need confirmation")
    func hidden() {
        let policy = TerminalSecurityPolicy()
        #expect(policy.pasteNeedsConfirmation("a\u{202E}b"))
        #expect(policy.pasteNeedsConfirmation("a\u{200B}b"))
        #expect(policy.pasteNeedsConfirmation("a\u{85}b"))
        #expect(policy.pasteNeedsConfirmation("a\u{2066}b"))
    }

    @Test("Opting out disables confirmation")
    func optOut() {
        var policy = TerminalSecurityPolicy()
        policy.confirmMultilinePaste = false
        #expect(!policy.pasteNeedsConfirmation("a\nb"))
    }
}

@Suite("Hidden characters")
struct HiddenCharacterTests {
    @Test("Plain text has none")
    func plain() {
        #expect(!TerminalTextVisibility.hasHiddenCharacters("ls -la\tpath"))
        #expect(TerminalTextVisibility.visible("a\nb\tc") == "a\nb\tc")
    }

    @Test("Controls, bidi, zero-width and C1 are written as code points")
    func visible() {
        #expect(TerminalTextVisibility.visible("a\u{1B}b") == "a\u{27E8}U+001B\u{27E9}b")
        #expect(TerminalTextVisibility.visible("a\u{202E}b") == "a\u{27E8}U+202E\u{27E9}b")
        #expect(TerminalTextVisibility.visible("a\u{200B}b") == "a\u{27E8}U+200B\u{27E9}b")
        #expect(TerminalTextVisibility.visible("a\u{85}b") == "a\u{27E8}U+0085\u{27E9}b")
        #expect(TerminalTextVisibility.visible("a\u{7F}b") == "a\u{27E8}U+007F\u{27E9}b")
    }
}

struct ParserLimitTests {
    @Test func decoderLimits() {
        let options = ParserLimits.options(history: .max)
        #expect(options.maximumOscBytes == 1_398_120)
        #expect(options.kittyGraphics.storageLimitBytesPerScreen == 0)
        #expect(options.inlineImages.maximumDecodedBytes == 0)
        #expect(options.scrollback == 100_000)
        let filter = ControlStringFilter()
        let input = Array("\u{1b}Pq~\u{1b}\\\u{1b}_Gi=1;AAAA\u{1b}\\АЯ".utf8)
        let output = input.flatMap { filter.filter(Data([$0])) }
        #expect(output == Array("\u{1b}X\u{1b}\\\u{1b}X\u{1b}\\АЯ".utf8))
        #expect(filter.filter(Data([0x90, 0x71, 0x9c, 0x9f, 0x47, 0x9c])) ==
                [0x1b, 0x58, 0x1b, 0x5c, 0x1b, 0x58, 0x1b, 0x5c])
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

    @MainActor @Test func runningParser() async throws {
        let oversized = "\u{1b}]0;" + String(repeating: "x", count: 65536) + "\u{7}"
        let payload = oversized + "\u{1b}Pq~\u{1b}\\\u{1b}_Gi=1,a=q;AAAA\u{1b}\\\u{1b}[cdone"
        let data = Data(payload.utf8)
        let io = ScriptIO([data.prefix(65536), data.dropFirst(65536)])
        let session = TerminalSession(io: io)
        defer { session.dispose() }
        session.policy = TerminalSecurityPolicy()
        try await until { await !session.isRunning }
        #expect(session.title.isEmpty)
        #expect(session.visibleRows.joined().contains("done"))
        try await until { !io.sent.isEmpty }
        #expect(io.sent == Data("\u{1b}[?65;1;2;6;21;22;17;28c".utf8))
    }

    @MainActor @Test func dcsQueries() async throws {
        let oversized = "\u{1b}P$q" + String(repeating: "m", count: 65536) + "\u{1b}\\"
        let chunks = [
            Data(oversized.utf8.prefix(65536)),
            Data(oversized.utf8.dropFirst(65536)),
            Data("\u{1b}P$".utf8), Data("qm\u{1b}".utf8), Data("\\".utf8),
            Data([0x90] + Array("+q436f".utf8) + [0x9c]),
        ]
        let io = ScriptIO(chunks)
        let session = TerminalSession(io: io)
        defer { session.dispose() }
        try await until { await !session.isRunning }
        try await until { io.sent.count >= 27 }
        #expect(io.sent == Data("\u{1b}P1$r0m\u{1b}\\\u{1b}P1+r436F=323536\u{1b}\\".utf8))
    }
}
