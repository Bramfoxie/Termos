import Foundation
import TermosSSH
import TermosStore
import Testing

@testable import TermosSession
@testable import TermosTerminal

@MainActor
@Suite("Sudo fill offer")
struct SudoFillOfferTests {
    static let classic = "[sudo] password for deploy: "
    static let sudoRs = "[sudo: authenticate] Password: "

    /// Counts reads, so a test can tell that the offer did not touch the secret.
    final class CountingSecretStore: SecretStore, @unchecked Sendable {
        let loads = Locked(0)
        let denies = Locked(false)
        private let base = InMemorySecretStore()
        func save(_ secret: String, ref: UUID) throws -> UUID { try base.save(secret, ref: ref) }
        func load(_ ref: UUID) throws -> String? {
            loads.update { $0 += 1 }
            if denies.get() { throw StoreError.secretAccessDenied }
            return try base.load(ref)
        }
        func delete(_ ref: UUID) throws { try base.delete(ref) }
        func listReferences() throws -> Set<UUID> { try base.listReferences() }
        func creationDate(of ref: UUID) throws -> Date? { try base.creationDate(of: ref) }
    }

    @MainActor struct Rig {
        let engine: SessionEngine
        let transport: FakeTransport
        let hosts: LiveHostRepository
        let identities: LiveIdentityRepository
        let secrets: CountingSecretStore
        let host: HostSnapshot
        let session: Session
        let terminal: TerminalSession
        let offer: SudoFillOffer

        var shell: FakeShell { transport.last!.shells.get().last! }

        /// Feeds output to the terminal as the shell would, and lets the terminal report it.
        func output(_ text: String) async {
            shell.push(text)
            let expected = text.split(separator: "\r\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            _ = await eventually { terminal.cursorLine()?.text == expected.trimmingCharacters(in: .whitespaces) }
            terminal.noteUpdate()
        }

        func offered() async -> Bool {
            await eventually { offer.current != nil }
        }
    }

    func rig(identity: NewIdentity? = NewIdentity(name: "Login", username: "deploy", kind: .password, secret: .password("hunter2"))) async throws -> Rig {
        let container = try makeStoreContainer(inMemory: true)
        let secrets = CountingSecretStore()
        let hosts = LiveHostRepository(container: container, secretStore: secrets)
        let identities = LiveIdentityRepository(container: container, secretStore: secrets)
        var saved: IdentitySnapshot?
        if let identity { saved = try await identities.create(identity) }
        let host = try await hosts.create(NewHost(label: "web", hostname: "10.0.0.1", identityID: saved?.id))
        let transport = FakeTransport()
        let engine = SessionEngine(
            transport: transport, resolver: StoreRouteResolver(hosts: hosts, identities: identities),
            hosts: hosts, clock: TestClock())
        let session = engine.open(.host(host.id))
        #expect(await eventually { session.state == .connected })
        let terminal = TerminalSession(io: session.io)
        terminal.resizeProbe(cols: 80, rows: 10)
        let offer = SudoFillOffer(session: session, terminal: terminal)
        return Rig(
            engine: engine, transport: transport, hosts: hosts, identities: identities, secrets: secrets,
            host: host, session: session, terminal: terminal, offer: offer)
    }

    func finish(_ rig: Rig) {
        rig.terminal.dispose()
        rig.engine.close(rig.session)
    }

    @Test("A classic sudo prompt is offered with the login it would fill")
    func classicPrompt() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output("$ sudo ls\r\n" + Self.classic)
        #expect(await rig.offered())
        #expect(rig.offer.current?.login == "deploy@10.0.0.1")
    }

    @Test("A sudo-rs prompt is offered")
    func sudoRsPrompt() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output(Self.sudoRs)
        #expect(await rig.offered())
    }

    @Test("A prompt split into pieces with colour codes is offered")
    func splitPrompt() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        rig.shell.push("\u{1b}[1m[sud")
        rig.shell.push("o]\u{1b}[0m password for \u{1b}[4mdeploy")
        await rig.output("\u{1b}[0m: ")
        #expect(await rig.offered())
    }

    @Test("Prompts that are not sudo are not offered")
    func otherPrompts() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        for line in ["Password: ", "deploy@host's password: ", "[sudo] password for deploy", "doas (deploy@host) password: "] {
            await rig.output("\r\n" + line)
            try await Task.sleep(for: .milliseconds(150))
            #expect(rig.offer.current == nil, "\(line)")
        }
    }

    @Test("A login without a saved password is never offered", arguments: [false, true])
    func noPassword(unknownHost: Bool) async throws {
        let rig = try await rig(identity: nil)
        defer { finish(rig) }
        await rig.output(Self.classic)
        try await Task.sleep(for: .milliseconds(150))
        #expect(rig.offer.current == nil)
        #expect(rig.session.passwordLogin == nil)
    }

    @Test("The saved password is not read to decide whether to offer")
    func secretUntouchedUntilFill() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        let before = rig.secrets.loads.get()
        await rig.output(Self.classic)
        #expect(await rig.offered())
        rig.offer.dismiss()
        await rig.output("\r\n" + Self.classic)
        #expect(await rig.offered())
        #expect(rig.secrets.loads.get() == before)
        rig.offer.fill()
        await rig.offer.fillTask?.value
        #expect(rig.secrets.loads.get() > before)
    }

    @Test("A click fills the password and a newline, once")
    func fillSendsThePassword() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output(Self.classic)
        #expect(await rig.offered())
        rig.offer.fill()
        rig.offer.fill()
        #expect(rig.offer.current == nil)
        await rig.offer.fillTask?.value
        #expect(rig.shell.writtenText == "hunter2\n")
        #expect(rig.offer.failure == nil)
    }

    @Test("A wrong password offers the repeated prompt again")
    func repeatedPrompt() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output(Self.classic)
        #expect(await rig.offered())
        rig.offer.fill()
        await rig.offer.fillTask?.value
        await rig.output("\r\nSorry, try again.\r\n" + Self.classic)
        #expect(await rig.offered())
        #expect(rig.offer.current != nil)
    }

    @Test("In the alternate screen a repeated prompt on the same row is offered again")
    func repeatedPromptInAlternateScreen() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output("\u{1b}[?1049h\u{1b}[10;1H" + Self.classic)
        #expect(await rig.offered())
        let row = rig.offer.current?.row
        rig.offer.fill()
        await rig.offer.fillTask?.value
        #expect(rig.offer.current == nil)
        // tmux repaints the pane in place, so the next prompt is on the same row.
        rig.shell.push("\u{1b}[10;1H\u{1b}[2KSorry, try again.")
        await rig.output("\u{1b}[10;1H\u{1b}[2K" + Self.classic)
        #expect(await rig.offered())
        #expect(rig.offer.current?.row == row)
    }

    @Test("A prompt the user closed stays closed when the same row is redrawn")
    func dismissedPromptStaysClosedInAlternateScreen() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output("\u{1b}[?1049h\u{1b}[10;1H" + Self.classic)
        #expect(await rig.offered())
        rig.offer.dismiss()
        rig.shell.push("\u{1b}[1;1Hclock")
        rig.terminal.noteUpdate()
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.offer.current == nil)
    }

    @Test("Tab fills while the offer shows and goes to the shell otherwise")
    func tabRouting() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        let tab = try #require(rig.terminal.onTab)
        #expect(!tab())
        await rig.output("$ ls\r\nfile\r\n$ ")
        #expect(!tab())
        await rig.output("\r\n" + Self.classic)
        #expect(await rig.offered())
        #expect(tab())
        await rig.offer.fillTask?.value
        #expect(rig.shell.writtenText == "hunter2\n")
        #expect(!tab())
    }

    @Test("Typing at the prompt hides the offer and it stays hidden for that prompt")
    func typingHides() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output(Self.classic)
        #expect(await rig.offered())
        rig.terminal.terminalView.send(txt: "x")
        #expect(await eventually { rig.offer.current == nil })
        rig.terminal.noteUpdate()
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.offer.current == nil)
        await rig.output("\r\nSorry, try again.\r\n" + Self.classic)
        #expect(await rig.offered())
    }

    @Test("Typing before the offer appears keeps it away")
    func typingBeforeTheOffer() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        rig.shell.push(Self.classic)
        _ = await eventually { rig.terminal.cursorLine()?.text.hasSuffix("deploy:") == true }
        rig.terminal.noteUpdate()
        rig.terminal.terminalView.send(txt: "x")
        try await Task.sleep(for: .milliseconds(250))
        #expect(rig.offer.current == nil)
    }

    @Test("Output that moves past the prompt hides the offer")
    func outputMovesOn() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output(Self.classic)
        #expect(await rig.offered())
        rig.shell.push("\r\nSorry, try again.\r\nfoo")
        _ = await eventually { rig.terminal.cursorLine()?.text == "foo" }
        rig.terminal.onUpdate?()
        #expect(rig.offer.current == nil)
    }

    @Test("Filling checks the cursor line again and sends nothing when it moved on")
    func recheckAtFill() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output(Self.classic)
        #expect(await rig.offered())
        rig.shell.push("\r\n$ ")
        _ = await eventually { rig.terminal.cursorLine()?.text == "$" }
        rig.offer.fill()
        await rig.offer.fillTask?.value
        #expect(rig.shell.writtenText.isEmpty)
        #expect(rig.offer.current == nil)
    }

    @Test("Dismissing hides the prompt but not the next one")
    func dismiss() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output(Self.classic)
        #expect(await rig.offered())
        rig.offer.dismiss()
        #expect(rig.offer.current == nil)
        rig.terminal.noteUpdate()
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.offer.current == nil)
        await rig.output("\r\n" + Self.classic)
        #expect(await rig.offered())
    }

    @Test("A disconnect hides the offer and a new shell does not inherit it")
    func disconnect() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output(Self.classic)
        #expect(await rig.offered())
        rig.session.disconnect()
        #expect(rig.offer.current == nil)
        rig.session.retry()
        #expect(await eventually { rig.session.state == .connected })
        #expect(rig.offer.current == nil)
    }

    @Test("A denied Keychain read sends nothing and says why")
    func deniedRead() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await rig.output(Self.classic)
        #expect(await rig.offered())
        rig.secrets.denies.set(true)
        rig.offer.fill()
        await rig.offer.fillTask?.value
        #expect(rig.offer.failure == .store(.secretAccessDenied))
        #expect(rig.shell.writtenText.isEmpty)
        rig.offer.dismissFailure()
        #expect(rig.offer.failure == nil)
    }

    @Test("A host edited after connecting is not given its new password")
    func editedHost() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        let other = try await rig.identities.create(
            NewIdentity(name: "Other", username: "root", kind: .password, secret: .password("other-secret")))
        _ = try await rig.hosts.update(
            rig.host.id, HostEdit(label: rig.host.label, hostname: rig.host.hostname, identityID: other.id))
        await rig.output(Self.classic)
        #expect(await rig.offered())
        rig.offer.fill()
        await rig.offer.fillTask?.value
        #expect(rig.offer.failure == .unavailable)
        #expect(rig.shell.writtenText.isEmpty)
    }
}
