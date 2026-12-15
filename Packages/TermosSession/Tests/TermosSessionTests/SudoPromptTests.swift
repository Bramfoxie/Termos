import Testing

@testable import TermosSession

@Suite("Sudo prompt")
struct SudoPromptTests {
    @Test("Classic sudo in any language", arguments: [
        "[sudo] password for tester:",
        "[sudo] password for tester: ",
        "[sudo] password for tester:\u{00A0}",
        "[sudo] \u{043F}\u{0430}\u{0440}\u{043E}\u{043B}\u{044C} \u{0434}\u{043B}\u{044F} tester:",
        "[sudo] Passwort f\u{00FC}r tester:",
        "[sudo] contrase\u{00F1}a para tester:",
        "[sudo] mot de passe de tester :",
        "[sudo] \u{7528}\u{6237} tester \u{7684}\u{5BC6}\u{7801}\u{FF1A}",
        "[sudo] tester \u{306E}\u{30D1}\u{30B9}\u{30EF}\u{30FC}\u{30C9}\u{FF1A} ",
        "[sudo] password for first.last@example.com:",
    ])
    func classic(_ line: String) {
        #expect(SudoPrompt.matches(line))
    }

    @Test("sudo-rs", arguments: [
        "[sudo: authenticate] Password:",
        "[sudo: authenticate] Password: ",
        "[sudo: authenticate] Password\u{FF1A}",
    ])
    func sudoRs(_ line: String) {
        #expect(SudoPrompt.matches(line))
    }

    @Test("A prompt to the right of a pane border", arguments: [
        "left pane text \u{2502} [sudo] password for tester:",
        "left pane text \u{2503}[sudo: authenticate] Password:",
        "left | [sudo] password for tester:",
    ])
    func besideAPane(_ line: String) {
        #expect(SudoPrompt.matches(line))
    }

    @Test("Other prompts and near misses", arguments: [
        "",
        ":",
        "Password:",
        "password:",
        "tester@host's password:",
        "Enter passphrase for key '/home/tester/.ssh/id_ed25519':",
        "doas (tester@host) password:",
        "(tester@host) Verification code:",
        "sudo password for tester:",
        "[sudo] password for tester",
        "[sudo]:",
        "[sudo] :",
        "[sudo]password for tester:",
        "[sudos] password for tester:",
        "[sudoers] password for tester:",
        "[sudo: authenticate] Password",
        "[sudo: authenticate] Pass:",
        "[sudo: authenticate] Password for tester:",
        "[sudo: authenticate]:",
        "[sudo] password for tester: hunter2",
        "[sudo: authenticate] Password: ***",
        "$ [sudo] password for tester:",
        "echo '[sudo] password for tester:",
        "tester@host:~$ sudo ls",
        "[sudo] password for tester:\u{0007}",
        "left pane text [sudo] password for tester:",
        "[sudo] password for tester: \u{2502} other pane text",
    ])
    func rejected(_ line: String) {
        #expect(!SudoPrompt.matches(line))
    }
}
