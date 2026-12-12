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
        let key = PromptPhase.addKey("stored")
        #expect(
            await key.answer("Enter passphrase for (stdin): ", handler: acceptHostKeys()) == "stored")
        #expect(await key.answer("user@server's password: ", handler: acceptHostKeys()) == nil)
        #expect(await key.answer("Enter passphrase for another key: ", handler: acceptHostKeys()) == nil)
    }

    @Test func interactiveImpersonation() async {
        let challenge = PromptPhase.interactive(endpoint)
        let text = "user@server's password: "
        let answer = await challenge.answer(text) { prompt in
            guard case .keyboardInteractive(let hop, let question, _) = prompt,
                hop == endpoint, question == text
            else { return .decline }
            return .value("explicit answer")
        }
        #expect(answer == "explicit answer")
        #expect(await challenge.answer(text) { _ in .accept } == nil)
    }
}
