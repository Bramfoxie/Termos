import Testing

@testable import TermosSSH

struct PromptClassifierTests {
    let endpoint = SSHEndpoint(host: "server", port: 2022, username: "user")

    @Test func scopedPassword() async {
        let password = PromptPhase.password(endpoint, "stored")
        let passwordText = "user@server's password: "
        #expect(await password.answer(passwordText, handler: acceptHostKeys()) == "stored")
        for ambiguous in [
            "Password:", "other@server's password: ", "Enter passphrase for (stdin): ",
            "prefix " + passwordText,
        ] {
            #expect(await password.answer(ambiguous, handler: acceptHostKeys()) == nil)
        }
    }

    @Test func scopedPassphrase() async {
        let key = PromptPhase.addKey("stored", KeyLoadState())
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
        _ = await PromptPhase.addKey(nil, declined).answer("Enter passphrase for (stdin): ") { _ in .decline }
        #expect(declined.outcome == (answered: false, declined: true))
        let answered = KeyLoadState()
        _ = await PromptPhase.addKey(nil, answered).answer("Enter passphrase for (stdin): ") { _ in
            .value("typed")
        }
        #expect(answered.outcome == (answered: true, declined: false))
    }
}
