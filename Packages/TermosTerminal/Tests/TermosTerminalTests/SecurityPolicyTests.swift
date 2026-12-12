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

@Suite("Image policy defaults")
struct ImagePolicyTests {
    @Test("Kitty images on with a 32 MiB cap")
    func defaults() {
        let policy = TerminalSecurityPolicy()
        #expect(policy.allowKittyImages)
        #expect(policy.maxKittyImageBytesPerScreen == 32 * 1024 * 1024)
    }
}
