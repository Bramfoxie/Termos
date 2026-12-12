@testable import TermosSSH
import Testing

@Suite("Prompt classification")
struct PromptClassifierTests {
    @Test("Unknown host confirm carries key type and fingerprint")
    func unknownHostConfirm() {
        let text = """
            The authenticity of host '[127.0.0.1]:22239 ([127.0.0.1]:22239)' can't be established.
            ED25519 key fingerprint is: SHA256:lZg7Yk+ABCD0123456789efghijklmnopqrstuv.
            This key is not known by any other names.
            Are you sure you want to continue connecting (yes/no/[fingerprint])?
            """
        #expect(
            SSHPromptClassifier.classify(text) == .hostKeyConfirm(
                keyType: "ED25519",
                fingerprint: "SHA256:lZg7Yk+ABCD0123456789efghijklmnopqrstuv",
                changed: false))
    }

    @Test("Unknown host confirm accepts the older colon-less form")
    func unknownHostLegacy() {
        let text = """
            The authenticity of host 'example.com' can't be established.
            RSA key fingerprint is SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA.
            Are you sure you want to continue connecting (yes/no/[fingerprint])?
            """
        #expect(
            SSHPromptClassifier.classify(text) == .hostKeyConfirm(
                keyType: "RSA",
                fingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                changed: false))
    }

    @Test("Unknown host confirm accepts RSA with MD5 fingerprint")
    func unknownHostRSA() {
        let text = """
            The authenticity of host 'example.com (93.184.216.34)' can't be established.
            RSA key fingerprint is: MD5:aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99.
            Are you sure you want to continue connecting (yes/no/[fingerprint])?
            """
        #expect(
            SSHPromptClassifier.classify(text) == .hostKeyConfirm(
                keyType: "RSA",
                fingerprint: "MD5:aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99",
                changed: false))
    }

    @Test("Changed host key confirm is flagged")
    func changedHostConfirm() {
        let text = """
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            The fingerprint for the ED25519 key sent by the remote host is
            SHA256:qRsT0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdef.
            Are you sure you want to continue connecting (yes/no/[fingerprint])?
            """
        #expect(
            SSHPromptClassifier.classify(text) == .hostKeyConfirm(
                keyType: "ED25519",
                fingerprint: "SHA256:qRsT0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdef",
                changed: true))
    }

    @Test("Key passphrase names the key file")
    func passphraseWithPath() {
        #expect(
            SSHPromptClassifier.classify("Enter passphrase for key '/tmp/run/id_protected': ")
                == .passphrase(description: "/tmp/run/id_protected"))
    }

    @Test("Agent passphrase names stdin")
    func passphraseFromStdin() {
        #expect(
            SSHPromptClassifier.classify("Enter passphrase for (stdin): ")
                == .passphrase(description: "(stdin)"))
    }

    @Test("Password prompt carries user and host")
    func passwordPrompt() {
        #expect(
            SSHPromptClassifier.classify("bramfoxie@127.0.0.1's password: ")
                == .password(user: "bramfoxie", host: "127.0.0.1"))
    }

    @Test("Bare password challenge is keyboard-interactive")
    func barePasswordChallenge() {
        #expect(SSHPromptClassifier.classify("Password:") == .keyboardInteractive)
    }

    @Test("Parenthesized challenge is keyboard-interactive")
    func parenthesizedChallenge() {
        #expect(
            SSHPromptClassifier.classify("(bramfoxie@127.0.0.1) Password: ")
                == .keyboardInteractive)
    }

    @Test("One-time code challenge is keyboard-interactive")
    func verificationCodeChallenge() {
        #expect(
            SSHPromptClassifier.classify("Verification code: ") == .keyboardInteractive)
    }

    @Test("Unmatched text stays unknown")
    func unmatchedText() {
        #expect(SSHPromptClassifier.classify("some unexpected banner") == .unknown)
        #expect(SSHPromptClassifier.classify("") == .unknown)
    }

    @Test("Confirm without fingerprint stays unknown")
    func confirmWithoutFingerprint() {
        #expect(
            SSHPromptClassifier.classify("Are you sure you want to continue connecting (yes/no)?")
                == .unknown)
    }
}
