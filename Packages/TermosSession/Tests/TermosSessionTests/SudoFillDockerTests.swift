import Foundation
import TermosSSH
import TermosStore
import Testing

@testable import TermosSession
@testable import TermosTerminal

/// Fills the saved password at the sudo prompts of the containers of Tests/Fixtures/sudo,
/// started by Tests/run-docker-sudo.sh, which also sets TERMOS_DOCKER_TESTS=1.
///
/// The terminal has no window here, so it never reports a frame. `Live.wait` reports one
/// whenever the screen text changed, which is what a visible terminal does.
@MainActor
@Suite("Docker sudo fill", .serialized, .timeLimit(.minutes(5)), .enabled(if: DockerEnvironment.enabled, "run Tests/run-docker-sudo.sh"))
struct SudoFillDockerTests {
    let docker = DockerTests()

    /// Gives out the real password until `wrong` is set, so a test can save a wrong one after
    /// the login worked.
    final class SwitchableSecrets: SecretStore, @unchecked Sendable {
        let wrong = Locked(false)
        let loads = Locked(0)
        private let base = InMemorySecretStore()
        func save(_ secret: String, ref: UUID) throws -> UUID { try base.save(secret, ref: ref) }
        func load(_ ref: UUID) throws -> String? {
            loads.update { $0 += 1 }
            return wrong.get() ? "not-the-password" : try base.load(ref)
        }
        func delete(_ ref: UUID) throws { try base.delete(ref) }
        func listReferences() throws -> Set<UUID> { try base.listReferences() }
        func creationDate(of ref: UUID) throws -> Date? { try base.creationDate(of: ref) }
    }

    @MainActor final class Live {
        let engine: SessionEngine
        let session: Session
        let terminal: TerminalSession
        let offer: SudoFillOffer
        let secrets: SwitchableSecrets
        let state: String
        private var lastScreen = ""

        init(engine: SessionEngine, session: Session, terminal: TerminalSession, offer: SudoFillOffer, secrets: SwitchableSecrets, state: String) {
            self.engine = engine
            self.session = session
            self.terminal = terminal
            self.offer = offer
            self.secrets = secrets
            self.state = state
        }

        /// Everything the terminal holds, scrollback included, one row per line.
        var screen: String {
            guard let snapshot = terminal.terminalView.terminalContentSnapshot(region: .all) else { return "" }
            return snapshot.rows.map { row in
                var text = ""
                for cell in row.cells { text += cell.isBlank ? (cell.width == 0 ? "" : " ") : cell.text }
                return text
            }.joined(separator: "\n")
        }

        func count(_ text: String) -> Int { screen.components(separatedBy: text).count - 1 }

        func wait(_ timeout: Duration = .seconds(25), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                let now = screen
                if now != lastScreen {
                    lastScreen = now
                    terminal.noteUpdate()
                }
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return condition()
        }

        func type(_ text: String) async throws {
            try await session.io.write(Data(text.utf8))
        }

        func close() async {
            terminal.dispose()
            await engine.shutdown(deadline: .seconds(10))
            try? FileManager.default.removeItem(atPath: state)
        }
    }

    func open(_ server: String, user: String = "tester") async throws -> Live {
        let endpoint = try DockerEnvironment.endpoint(server, user: user)
        let state = try DockerEnvironment.stateDirectory()
        let container = try makeStoreContainer(inMemory: true)
        let secrets = SwitchableSecrets()
        let hosts = LiveHostRepository(container: container, secretStore: secrets)
        let identities = LiveIdentityRepository(container: container, secretStore: secrets)
        let identity = try await identities.create(
            NewIdentity(name: "Login", username: user, kind: .password, secret: .password("fixture-pass")))
        let host = try await hosts.create(NewHost(
            label: server, hostname: endpoint.host, port: endpoint.port, identityID: identity.id))
        let transport = OpenSSHTransport(configuration: OpenSSHConfiguration(
            stateDirectory: state + "/ssh", askpassPath: DockerEnvironment.askpass, promptTimeout: 60))
        let engine = SessionEngine(
            transport: transport, resolver: StoreRouteResolver(hosts: hosts, identities: identities), hosts: hosts,
            sessionPolicy: DockerTests.fast, forwardPolicy: DockerTests.fast)
        let session = engine.open(.host(host.id))
        #expect(await docker.connect(session, DockerTests.trustAll) == .connected)
        let terminal = TerminalSession(io: session.io)
        terminal.resizeProbe(cols: 100, rows: 30)
        session.io.resize(cols: 100, rows: 30)
        let offer = SudoFillOffer(session: session, terminal: terminal)
        let live = Live(engine: engine, session: session, terminal: terminal, offer: offer, secrets: secrets, state: state)
        #expect(await live.wait { live.screen.contains("$") })
        return live
    }

    static let servers = ["debian", "ubuntu"]
    static let command = "sudo -k; sudo sh -c 'echo FILLED-$(id -u)'"

    @Test("The prompt is recognized, filled and accepted", arguments: ["debian", "ubuntu"])
    func fills(server: String) async throws {
        let live = try await open(server)
        try await live.type(Self.command + "\n")
        #expect(await live.wait { live.offer.current != nil })
        #expect(live.offer.current?.login.hasPrefix("tester@127.0.0.1") == true)
        let before = live.secrets.loads.get()
        live.offer.fill()
        #expect(await live.wait { live.screen.contains("FILLED-0") })
        #expect(live.secrets.loads.get() > before, "the secret is read when the user fills")
        #expect(!live.screen.contains("fixture-pass"))
        #expect(live.offer.current == nil)
        #expect(live.offer.failure == nil)
        await live.close()
    }

    @Test("Tab fills the prompt too", arguments: ["debian", "ubuntu"])
    func tabFills(server: String) async throws {
        let live = try await open(server)
        try await live.type(Self.command + "\n")
        #expect(await live.wait { live.offer.current != nil })
        #expect(live.terminal.onTab?() == true)
        #expect(await live.wait { live.screen.contains("FILLED-0") })
        await live.close()
    }

    @Test("A wrong password offers the repeated prompt again", arguments: ["debian", "ubuntu"])
    func wrongPassword(server: String) async throws {
        let live = try await open(server)
        live.secrets.wrong.set(true)
        try await live.type(Self.command + "\n")
        #expect(await live.wait { live.offer.current != nil })
        live.offer.fill()
        #expect(await live.wait { live.offer.current == nil })
        let first = live.count("assword")
        #expect(await live.wait(.seconds(30)) { live.offer.current != nil && live.count("assword") > first })
        live.secrets.wrong.set(false)
        live.offer.fill()
        #expect(await live.wait { live.screen.contains("FILLED-0") })
        await live.close()
    }

    @Test("A Russian prompt is recognized")
    func russian() async throws {
        let live = try await open("debian")
        try await live.type("sudo -k; LC_ALL=ru_RU.UTF-8 sudo sh -c 'echo FILLED-$(id -u)'\n")
        #expect(await live.wait { live.offer.current != nil })
        #expect(live.screen.contains("пароль для tester"))
        live.offer.fill()
        #expect(await live.wait { live.screen.contains("FILLED-0") })
        await live.close()
    }

    @Test("Other password prompts are not offered")
    func otherPrompts() async throws {
        let live = try await open("debian")
        let before = live.secrets.loads.get()
        try await live.type("read -p 'Password: ' x\n")
        #expect(await live.wait { live.screen.contains("Password:") })
        try await Task.sleep(for: .milliseconds(600))
        #expect(live.offer.current == nil)
        try await live.type("\n")
        try await live.type("su -c true\n")
        #expect(await live.wait { live.count("Password:") >= 2 })
        try await Task.sleep(for: .milliseconds(600))
        #expect(live.offer.current == nil)
        #expect(live.secrets.loads.get() == before)
        await live.close()
    }

    @Test("Typing the password by hand hides the offer")
    func typingHides() async throws {
        let live = try await open("debian")
        try await live.type(Self.command + "\n")
        #expect(await live.wait { live.offer.current != nil })
        // Typing goes through the terminal's send in the app; the hook is what it calls.
        live.terminal.onUserInput?()
        #expect(live.offer.current == nil)
        await live.close()
    }

    @Test("The prompt inside tmux and screen is offered", arguments: [
        ("debian", "tmux new-session"), ("ubuntu", "tmux new-session"),
        ("debian", "printf 'startup_message off\\n' > /tmp/sc; screen -c /tmp/sc"),
    ])
    func multiplexers(server: String, start: String) async throws {
        let live = try await open(server)
        try await live.type(start + "\n")
        try await Task.sleep(for: .milliseconds(1500))
        try await live.type(Self.command + "\n")
        #expect(await live.wait { live.offer.current != nil })
        #expect(live.offer.current?.login.hasPrefix("tester@127.0.0.1") == true)
        live.offer.fill()
        #expect(await live.wait { live.screen.contains("FILLED-0") })
        await live.close()
    }
}
