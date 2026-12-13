import Testing

@testable import TermosSSH

struct PromptClassifierTests {
    let endpoint = SSHEndpoint(host: "server", port: 2022, username: "user")
    var keyPrompt: KeyPrompt { KeyPrompt(endpoint: endpoint, hop: 1, credential: 2, fingerprint: "SHA256:x") }
    let passwordText = "user@server's password: "

    @Test func scopedPassword() async {
        let password = PromptPhase.password(endpoint, hop: 0, "stored")
        #expect(await password.answer(passwordText, handler: acceptHostKeys()) == "stored")
        for ambiguous in [
            "Password:", "other@server's password: ", "Enter passphrase for (stdin): ",
            "prefix " + passwordText,
        ] {
            #expect(await password.answer(ambiguous, handler: acceptHostKeys()) == nil)
        }
    }

    @Test func scopedPassphrase() async {
        let key = PromptPhase.addKey("stored", KeyLoadState(), keyPrompt)
        #expect(
            await key.answer("Enter passphrase for (stdin): ", handler: acceptHostKeys()) == "stored")
        #expect(await key.answer("user@server's password: ", handler: acceptHostKeys()) == nil)
        #expect(await key.answer("Enter passphrase for another key: ", handler: acceptHostKeys()) == nil)
    }

    @Test func interactiveImpersonation() async {
        let challenge = PromptPhase.interactive(endpoint, hop: 1, ChallengeCounter())
        let text = "user@server's password: "
        let answer = await challenge.answer(text) { prompt in
            guard case .keyboardInteractive(let actual, 1, 1, let question) = prompt,
                actual == endpoint, question == text
            else { return .decline }
            return .value("explicit answer")
        }
        #expect(answer == "explicit answer")
        #expect(await challenge.answer(text) { _ in .accept } == nil)
        let numbers = LockedArray<Int>()
        _ = await challenge.answer("Code: ") { prompt in
            if case .keyboardInteractive(_, _, let number, _) = prompt { numbers.append(number) }
            return .decline
        }
        #expect(numbers.all == [3])
    }

    @Test func passphraseOutcomeIsRecorded() async {
        let declined = KeyLoadState()
        _ = await PromptPhase.addKey(nil, declined, keyPrompt).answer("Enter passphrase for (stdin): ") { _ in .decline }
        #expect(declined.outcome == (answered: false, declined: true))
        let answered = KeyLoadState()
        _ = await PromptPhase.addKey(nil, answered, keyPrompt).answer("Enter passphrase for (stdin): ") { _ in
            .value("typed")
        }
        #expect(answered.outcome == (answered: true, declined: false))
    }

    @Test func passphrasePromptNamesTheKey() async {
        let reply = await PromptPhase.addKey(nil, KeyLoadState(), keyPrompt).answer(
            "Enter passphrase for (stdin): "
        ) { prompt in
            guard case .keyPassphrase(let actual, 1, 2, "SHA256:x") = prompt, actual == endpoint else {
                return .decline
            }
            return .value("typed")
        }
        #expect(reply == "typed")
    }

    @Test func fingerprintComesFromThePublicHalf() throws {
        let keys = try SharedKeys.shared.get()
        #expect(KeyFingerprint.of(pem: keys.protectedPEM) == publicKeyFingerprint(keys.protectedPub))
        #expect(KeyFingerprint.of(pem: keys.ed25519PEM) == publicKeyFingerprint(keys.ed25519Pub))
        #expect(KeyFingerprint.of(pem: "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----") == nil)
    }
}
