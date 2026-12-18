import Testing

@testable import TermosSSH

struct PromptClassifierTests {
    let endpoint = SSHEndpoint(host: "server", port: 2022, username: "user")
    var keyPrompt: KeyPrompt { KeyPrompt(endpoint: endpoint, hop: 1, credential: 2, fingerprint: "SHA256:x") }
    let passwordText = "user@server's password: "

    @Test func scopedPassword() async {
        let password = PromptPhase.password(endpoint, hop: 0, "stored", askAfterSecret: false, AnswerState())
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
        let challenge = PromptPhase.interactive(endpoint, hop: 1, ChallengeCounter(), AnswerState())
        let text = "user@server's password: "
        let answer = await challenge.answer(text) { prompt in
            guard case .keyboardInteractive(let actual, 1, 1, let question) = prompt,
                actual == endpoint, question == text
            else { return .decline }
            return .value("explicit answer")
        }
        #expect(answer == "explicit answer")
        let numbers = LockedArray<Int>()
        _ = await challenge.answer("Code: ") { prompt in
            if case .keyboardInteractive(_, _, let number, _) = prompt { numbers.append(number) }
            return .value("1")
        }
        #expect(numbers.all == [2])
        #expect(await challenge.answer(text) { _ in .accept } == nil)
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

    @Test func rejectedSecretAsksTheHandlerOnLastCredential() async {
        let state = AnswerState()
        let phase = PromptPhase.password(endpoint, hop: 1, "stored", askAfterSecret: true, state)
        let seen = LockedArray<String>()
        let handler: SSHPromptHandler = { prompt in
            guard case .passwordAttempt(let actual, let hop, let attempt) = prompt else { return .decline }
            seen.append("\(actual.host) \(hop) \(attempt)")
            return .value("typed \(attempt)")
        }
        #expect(await phase.answer(passwordText, handler: handler) == "stored")
        #expect(await phase.answer(passwordText, handler: handler) == "typed 2")
        #expect(await phase.answer(passwordText, handler: handler) == "typed 3")
        #expect(seen.all == ["server 1 2", "server 1 3"])
        #expect(!state.gaveUp)
    }

    @Test func rejectedSecretGivesUpBeforeAnotherCredential() async {
        let state = AnswerState()
        let phase = PromptPhase.password(endpoint, hop: 0, "stored", askAfterSecret: false, state)
        #expect(await phase.answer(passwordText, handler: acceptHostKeys()) == "stored")
        #expect(await phase.answer(passwordText) { _ in .value("never asked") } == nil)
        #expect(state.gaveUp)
    }

    @Test func spentPasswordCountsIntoTheNextCredentialPrompt() async {
        let state = AnswerState(startingAt: 1)
        let phase = PromptPhase.password(endpoint, hop: 0, nil, askAfterSecret: true, state)
        let attempts = LockedArray<Int>()
        let handler: SSHPromptHandler = { prompt in
            guard case .passwordAttempt(_, _, let attempt) = prompt else { return .decline }
            attempts.append(attempt)
            return .value("typed")
        }
        #expect(await phase.answer(passwordText, handler: handler) == "typed")
        #expect(attempts.all == [2])
    }

    @Test func aConfiguredPasswordAfterASpentOneIsStillAnswered() async {
        let phase = PromptPhase.password(endpoint, hop: 0, "stored", askAfterSecret: true, AnswerState(startingAt: 1))
        let attempts = LockedArray<Int>()
        let handler: SSHPromptHandler = { prompt in
            guard case .passwordAttempt(_, _, let attempt) = prompt else { return .decline }
            attempts.append(attempt)
            return .value("typed")
        }
        #expect(await phase.answer(passwordText, handler: handler) == "stored")
        #expect(attempts.all.isEmpty)
        #expect(await phase.answer(passwordText, handler: handler) == "typed")
        #expect(attempts.all == [3])
    }

    @Test func promptedPasswordCountsAttemptsUntilDeclined() async {
        let state = AnswerState()
        let phase = PromptPhase.password(endpoint, hop: 0, nil, askAfterSecret: true, state)
        let attempts = LockedArray<Int>()
        let handler: SSHPromptHandler = { prompt in
            guard case .passwordAttempt(_, _, let attempt) = prompt else { return .decline }
            attempts.append(attempt)
            return attempt < 3 ? .value("wrong") : .decline
        }
        #expect(await phase.answer(passwordText, handler: handler) == "wrong")
        #expect(!state.gaveUp)
        #expect(await phase.answer(passwordText, handler: handler) == "wrong")
        #expect(await phase.answer(passwordText, handler: handler) == nil)
        #expect(attempts.all == [1, 2, 3])
        #expect(state.gaveUp)
        #expect(await phase.answer(passwordText, handler: handler) == nil)
        #expect(attempts.all == [1, 2, 3])
    }

    @Test func declinedChallengeGivesUp() async {
        let state = AnswerState()
        let phase = PromptPhase.interactive(endpoint, hop: 0, ChallengeCounter(), state)
        #expect(await phase.answer("Code: ") { _ in .value("1") } == "1")
        #expect(!state.gaveUp)
        #expect(await phase.answer("Code: ") { _ in .decline } == nil)
        #expect(state.gaveUp)
        #expect(await phase.answer("Code: ") { _ in .value("2") } == nil)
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
