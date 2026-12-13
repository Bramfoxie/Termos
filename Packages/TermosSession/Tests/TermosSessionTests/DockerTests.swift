import Darwin
import Foundation
import TermosSSH
import TermosStore
import Testing
@testable import TermosSession

/// Runs against the containers of Packages/TermosSSH/Tests/Fixtures/docker, started by
/// Tests/run-docker.sh, which also sets TERMOS_DOCKER_TESTS=1.
@MainActor
@Suite("Docker sessions", .serialized, .timeLimit(.minutes(3)), .enabled(if: DockerEnvironment.enabled, "run Tests/run-docker.sh"))
struct DockerTests {
    static let fast = ReconnectPolicy(
        base: .milliseconds(500), cap: .seconds(2), maxAttempts: 40, stablePeriod: .seconds(60), jitter: 0.2)

    struct Rig {
        let engine: SessionEngine
        let transport: CountingTransport
        let state: String
    }

    func rig(
        routes: [ConnectTarget: ConnectionRoute], credentials: [SSHEndpoint: [SSHCredential]], state: String? = nil
    ) throws -> Rig {
        let directory = try state ?? DockerEnvironment.stateDirectory()
        let transport = CountingTransport(
            OpenSSHTransport(configuration: OpenSSHConfiguration(
                stateDirectory: directory + "/ssh", askpassPath: DockerEnvironment.askpass, promptTimeout: 60)))
        let engine = SessionEngine(
            transport: transport, resolver: DirectResolver(routes: routes, credentials: credentials),
            sessionPolicy: Self.fast, forwardPolicy: Self.fast)
        return Rig(engine: engine, transport: transport, state: directory)
    }

    func finish(_ rig: Rig) async {
        await rig.engine.shutdown(deadline: .seconds(10))
        try? FileManager.default.removeItem(atPath: rig.state)
    }

    static func route(_ endpoint: SSHEndpoint, name: String = "target") -> ConnectionRoute {
        ConnectionRoute(hops: [RouteHop(name: name, endpoint: endpoint)])
    }

    /// Answers prompts until the session connects, fails or the time runs out. `handler`
    /// is asked once per prompt.
    @discardableResult
    func drive(
        _ state: @escaping () -> SessionState, answer: @escaping (PromptAnswer) -> Void = { _ in },
        handler: @escaping (SessionPrompt) -> PromptAnswer?, until done: (SessionState) -> Bool = { state in
            if case .connected = state { return true }
            if case .failed = state { return true }
            return false
        }, timeout: Duration = .seconds(60)
    ) async -> SessionState {
        let deadline = ContinuousClock.now + timeout
        var answered: SessionPrompt?
        while ContinuousClock.now < deadline {
            let current = state()
            if done(current) { return current }
            if case .waitingForUser(let prompt, _) = current {
                if prompt != answered {
                    answered = prompt
                    if let reply = handler(prompt) { answer(reply) }
                }
            } else {
                answered = nil
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return state()
    }

    func connect(_ session: Session, _ handler: @escaping (SessionPrompt) -> PromptAnswer?) async -> SessionState {
        await drive({ session.state }, answer: { session.answer($0) }, handler: handler)
    }

    static func trustAll(_ prompt: SessionPrompt) -> PromptAnswer? {
        prompt.isHostKey ? .trust : nil
    }

    func output(of session: Session, until marker: String, timeout: Duration = .seconds(20)) async throws -> String {
        var text = ""
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline, !text.contains(marker) {
            guard let chunk = try await session.io.read() else { break }
            text += String(decoding: chunk, as: UTF8.self)
        }
        return text
    }

    func run(_ command: String, in session: Session) async throws -> String {
        let marker = "__T\(Int.random(in: 1000...9999))__"
        let split = String(marker.prefix(4)) + "''" + String(marker.dropFirst(4))
        try await session.io.write(Data("\(command); echo \(split)\n".utf8))
        return try await output(of: session, until: marker + "\r\n")
    }

    @Test("Password login opens a shell that runs commands")
    func password() async throws {
        let endpoint = try DockerEnvironment.endpoint("password")
        let rig = try rig(routes: [.host(Fixture.hostID): Self.route(endpoint)], credentials: [endpoint: [.password("fixture-pass")]])
        let session = rig.engine.open(.host(Fixture.hostID))
        #expect(await connect(session, Self.trustAll) == .connected)
        #expect(try await run("id -un", in: session).contains("tester"))
        await finish(rig)
    }

    @Test("Key login with a second password factor")
    func key() async throws {
        let endpoint = try DockerEnvironment.endpoint("keypass")
        let credentials: [SSHCredential] = [
            .privateKeyWithAdditionalAuthentication(pem: try DockerEnvironment.key(), passphrase: nil, authentication: .password(nil))
        ]
        let rig = try rig(routes: [.host(Fixture.hostID): Self.route(endpoint)], credentials: [endpoint: credentials])
        let session = rig.engine.open(.host(Fixture.hostID))
        let state = await connect(session) { prompt in
            switch prompt {
            case .hostKeyUnknown: .trust
            case .password: .secret("second-pass", save: false)
            default: nil
            }
        }
        #expect(state == .connected)
        await finish(rig)
    }

    @Test("Keyboard-interactive challenges are answered one by one")
    func keyboardInteractive() async throws {
        let endpoint = try DockerEnvironment.endpoint("kbdint")
        let rig = try rig(routes: [.host(Fixture.hostID): Self.route(endpoint)], credentials: [endpoint: [.keyboardInteractive]])
        let session = rig.engine.open(.host(Fixture.hostID))
        var challenges: [Int] = []
        let state = await connect(session) { prompt in
            switch prompt {
            case .hostKeyUnknown: return .trust
            case .keyboardInteractive(_, let challenge, _):
                challenges.append(challenge)
                return .secret(challenge == 1 ? "kbd-pass" : "424242", save: false)
            default: return nil
            }
        }
        #expect(state == .connected)
        #expect(challenges == [1, 2])
        await finish(rig)
    }

    @Test("A jump host leads to the inner server")
    func jump() async throws {
        let jump = try DockerEnvironment.endpoint("jump")
        let inner = SSHEndpoint(host: "inner", port: 22, username: "tester")
        let route = ConnectionRoute(hops: [RouteHop(name: "jump", endpoint: jump), RouteHop(name: "inner", endpoint: inner)])
        let rig = try rig(
            routes: [.host(Fixture.hostID): route],
            credentials: [jump: [.password("jump-pass")], inner: [.password("inner-pass")]])
        let session = rig.engine.open(.host(Fixture.hostID))
        var hops: [String] = []
        let state = await connect(session) { prompt in
            if case .hostKeyUnknown(let hop, _, _) = prompt { hops.append(hop.name) }
            return Self.trustAll(prompt)
        }
        #expect(state == .connected)
        #expect(hops == ["jump", "inner"])
        #expect(try await run("hostname -i 2>/dev/null || hostname", in: session).count > 0)
        await finish(rig)
    }

    @Test("A wrong password prompts again and the right one connects")
    func wrongThenRight() async throws {
        let endpoint = try DockerEnvironment.endpoint("password")
        let rig = try rig(routes: [.host(Fixture.hostID): Self.route(endpoint)], credentials: [endpoint: [.none]])
        let session = rig.engine.open(.host(Fixture.hostID))
        var passwords = 0
        let state = await connect(session) { prompt in
            switch prompt {
            case .hostKeyUnknown: return .trust
            case .password:
                passwords += 1
                return .secret(passwords == 1 ? "wrong" : "fixture-pass", save: false)
            default: return nil
            }
        }
        #expect(state == .connected)
        #expect(passwords == 2)
        await finish(rig)
    }

    @Test("A rejected unknown host key fails; a later accept connects")
    func hostKeyRejectAndAccept() async throws {
        let endpoint = try DockerEnvironment.endpoint("pin")
        let rig = try rig(routes: [.host(Fixture.hostID): Self.route(endpoint)], credentials: [endpoint: [.password("fixture-pass")]])
        let session = rig.engine.open(.host(Fixture.hostID))
        let rejected = await connect(session) { $0.isHostKey ? .reject : nil }
        #expect(rejected == .failed(.ssh(.hostKeyRejected(endpoint: endpoint))))
        session.retry()
        #expect(await connect(session, Self.trustAll) == .connected)
        await finish(rig)
    }

    @Test("A changed host key shows the trusted fingerprint and waits")
    func changedHostKey() async throws {
        let endpoint = try DockerEnvironment.endpoint("rotate")
        let rig = try rig(routes: [.host(Fixture.hostID): Self.route(endpoint)], credentials: [endpoint: [.password("fixture-pass")]])
        let first = rig.engine.open(.host(Fixture.hostID))
        var trusted: String?
        #expect(await connect(first) { prompt in
            if case .hostKeyUnknown(_, _, let fingerprint) = prompt { trusted = fingerprint }
            return Self.trustAll(prompt)
        } == .connected)
        rig.engine.close(first)
        try DockerEnvironment.fixture("recreate", "rotate")
        let second = rig.engine.open(.host(Fixture.hostID))
        var old: String?
        var new: String?
        let rejected = await connect(second) { prompt in
            if case .hostKeyChanged(_, _, let previous, let offered) = prompt {
                old = previous
                new = offered
                return .reject
            }
            return nil
        }
        #expect(rejected == .failed(.ssh(.hostKeyChanged(endpoint: endpoint))))
        #expect(old != nil && old == trusted)
        #expect(new != nil && new != trusted)
        second.retry()
        #expect(await connect(second, Self.trustAll) == .connected)
        await finish(rig)
    }

    @Test("A dropped connection reconnects; a restarted server with new keys waits for trust")
    func reconnect() async throws {
        let endpoint = try DockerEnvironment.endpoint("loss")
        let rig = try rig(routes: [.host(Fixture.hostID): Self.route(endpoint)], credentials: [endpoint: [.password("fixture-pass")]])
        let session = rig.engine.open(.host(Fixture.hostID))
        #expect(await connect(session, Self.trustAll) == .connected)
        let reader = Task { while (try? await session.io.read()) != nil {} }
        defer { reader.cancel() }
        let io = session.io

        _ = try? DockerEnvironment.docker("exec", try DockerEnvironment.container("loss"), "pkill", "-KILL", "-u", "tester")
        let dropped = await drive({ session.state }, handler: { _ in nil }, until: { state in
            if case .reconnecting = state { return true }
            return false
        }, timeout: .seconds(30))
        if case .reconnecting = dropped {} else { Issue.record("expected reconnecting, got \(dropped)") }
        #expect(await connect(session) { _ in nil } == .connected)
        #expect(session.reconnectCount == 1)
        #expect(session.io === io)

        try DockerEnvironment.fixture("kill", "loss")
        try DockerEnvironment.fixture("recreate", "loss")
        let waiting = await drive({ session.state }, handler: { _ in nil }, until: { state in
            if case .waitingForUser(.hostKeyChanged, _) = state { return true }
            if case .failed = state { return true }
            return false
        })
        guard case .waitingForUser(.hostKeyChanged, _) = waiting else {
            Issue.record("expected a changed host key prompt, got \(waiting)")
            await finish(rig)
            return
        }
        session.answer(.trust)
        #expect(await connect(session) { _ in nil } == .connected)
        #expect(session.reconnectCount == 2)
        await finish(rig)
    }

    func forwardRig() throws -> (Rig, SSHEndpoint) {
        let endpoint = try DockerEnvironment.endpoint("password")
        let rig = try rig(routes: [.host(Fixture.hostID): Self.route(endpoint)], credentials: [endpoint: [.password("fixture-pass")]])
        return (rig, endpoint)
    }

    func waitActive(_ engine: SessionEngine, _ id: UUID) async -> [UUID: Int]? {
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline {
            switch engine.forwards.state(of: id) {
            case .active(let ports, _): return ports
            case .waitingForUser(let prompt) where prompt.isHostKey: engine.forwards.answer(.trust, for: id)
            case .failed: return nil
            default: break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    @Test("Local, remote and dynamic forwards carry data")
    func forwardRoundTrips() async throws {
        let (rig, _) = try forwardRig()
        let localPort = try TCP.freePort()
        let local = Fixture.forward(kind: .local, rules: [
            ForwardRule(listenPort: localPort, destinationHost: "127.0.0.1", destinationPort: 7000)
        ])
        rig.engine.forwards.start(local)
        #expect(await waitActive(rig.engine, local.id) != nil)
        #expect(try TCP.echo(port: localPort) == "ping\n")

        let socksPort = try TCP.freePort()
        let dynamic = Fixture.forward(kind: .dynamic, rules: [ForwardRule(listenPort: socksPort)])
        rig.engine.forwards.start(dynamic)
        #expect(await waitActive(rig.engine, dynamic.id) != nil)
        #expect(try TCP.socksEcho(port: socksPort, target: 7000) == "ping\n")

        let server = try TCP.oneShotEchoServer()
        let remotePort = Int.random(in: 20000..<30000)
        let remote = Fixture.forward(kind: .remote, rules: [
            ForwardRule(listenPort: remotePort, destinationHost: "127.0.0.1", destinationPort: server.port)
        ])
        rig.engine.forwards.start(remote)
        #expect(await waitActive(rig.engine, remote.id)?.values.first == remotePort)
        let connection = try #require(rig.engine.pool.connection(for: Self.route(try DockerEnvironment.endpoint("password")).key))
        let reply = try await connection.exec("printf 'ping\\n' | nc -w 5 127.0.0.1 \(remotePort)", stdin: nil, timeout: 20)
        #expect(reply.stdoutText == "ping\n")
        await server.done.value
        #expect(rig.transport.count.get() == 1)
        await finish(rig)
    }

    @Test("A local port in use fails with its reason")
    func portInUse() async throws {
        let (rig, _) = try forwardRig()
        let port = try TCP.freePort()
        let holder = try TCP.listen(port: port)
        defer { close(holder) }
        let rule = ForwardRule(listenPort: port, destinationHost: "127.0.0.1", destinationPort: 7000)
        let forward = Fixture.forward(rules: [rule])
        rig.engine.forwards.start(forward)
        #expect(await waitActive(rig.engine, forward.id) == nil)
        guard case .failed(.rule(rule.id, .localPortInUse, port, let found)) = rig.engine.forwards.state(of: forward.id) else {
            Issue.record("state is \(rig.engine.forwards.state(of: forward.id))")
            await finish(rig)
            return
        }
        #expect(found?.pid == getpid())
        await finish(rig)
    }

    @Test("Two shells and a forward share one connection")
    func shared() async throws {
        let (rig, _) = try forwardRig()
        let first = rig.engine.open(.host(Fixture.hostID))
        #expect(await connect(first, Self.trustAll) == .connected)
        let second = rig.engine.open(.host(Fixture.hostID))
        #expect(await connect(second, Self.trustAll) == .connected)
        let port = try TCP.freePort()
        let forward = Fixture.forward(rules: [ForwardRule(listenPort: port, destinationHost: "127.0.0.1", destinationPort: 7000)])
        rig.engine.forwards.start(forward)
        #expect(await waitActive(rig.engine, forward.id) != nil)
        #expect(rig.transport.count.get() == 1)
        #expect(rig.engine.pool.connectionCount == 1)
        #expect(try await run("echo one", in: first).contains("one"))
        #expect(try await run("echo two", in: second).contains("two"))
        #expect(try TCP.echo(port: port) == "ping\n")
        rig.engine.close(first)
        rig.engine.close(second)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try TCP.echo(port: port) == "ping\n")
        await finish(rig)
    }

    func commandSession(_ rig: Rig) async throws -> CommandSession {
        let command = rig.engine.commandSession(for: .host(Fixture.hostID))
        let connecting = Task { try await command.connect() }
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline, command.state != .connected {
            if case .waitingForUser(let prompt) = command.state, prompt.isHostKey { command.answer(.trust) }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await connecting.value
        return command
    }

    func collect(
        _ session: CommandSession, _ command: String, sudoPassword: String? = nil, validate: String = RemoteCommandScript.sudoValidation
    ) async throws -> (status: Int32, output: String) {
        let text = Locked("")
        let status = try await session.run(command, sudoPassword: sudoPassword, validate: validate) { _, chunk in
            text.update { $0 += String(decoding: chunk, as: UTF8.self) }
        }
        return (status, text.get())
    }

    @Test("Cancelling a command ends its process group on the server")
    func commandStopsOnTheServer() async throws {
        let (rig, _) = try forwardRig()
        let session = try await commandSession(rig)
        let marker = "/tmp/termos-stop-\(UUID().uuidString.prefix(8))"
        let running = Task { try await session.run("sleep 3; touch \(marker)") { _ in } }
        try await Task.sleep(for: .seconds(1))
        running.cancel()
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        try await Task.sleep(for: .seconds(3))
        let check = try await collect(session, "test -e \(marker); echo exists=$?; ps -o args | grep -c '[s]leep 3'")
        #expect(check.output == "exists=1\n0\n")
        session.close()
        await finish(rig)
    }

    @Test("A sudo password reaches validation and never the command")
    func sudoPasswordStaysOutOfTheCommand() async throws {
        let (rig, _) = try forwardRig()
        let session = try await commandSession(rig)
        let validate = #"{ IFS= read -r x; [ "$x" = 'fixture pass'\''s' ]; }"#
        let ran = try await collect(session, "cat; echo done", sudoPassword: "fixture pass's", validate: validate)
        #expect(ran.status == 0)
        #expect(ran.output == "done\n")
        let refused = try await collect(session, "echo ran", sudoPassword: "wrong", validate: validate)
        #expect(refused.status != 0)
        #expect(!refused.output.contains("ran"))
        let plain = try await collect(session, "cat; echo $0 >&2")
        #expect(plain.output == "/bin/sh\n")
        session.close()
        await finish(rig)
    }

    @Test("200 MB of output streams with bounded memory")
    func flood() async throws {
        let endpoint = try DockerEnvironment.endpoint("password")
        let rig = try rig(routes: [.host(Fixture.hostID): Self.route(endpoint)], credentials: [endpoint: [.password("fixture-pass")]])
        let session = rig.engine.open(.host(Fixture.hostID))
        #expect(await connect(session, Self.trustAll) == .connected)
        _ = try await run("stty -echo", in: session)
        let total = 200_000_000
        try await session.io.write(Data("head -c \(total) /dev/zero | tr '\\0' a; echo; echo __F''LOOD__\n".utf8))
        let baseline = residentMemory()
        var peak = baseline
        var received = 0
        var tail = ""
        let started = ContinuousClock.now
        var paused = false
        while !tail.contains("__FLOOD__") {
            guard let chunk = try await session.io.read() else { break }
            received += chunk.count
            tail = String((tail + String(decoding: chunk.suffix(64), as: UTF8.self)).suffix(128))
            if !paused, received > 20_000_000 {
                paused = true
                try await Task.sleep(for: .seconds(2))
            }
            if received % (8 << 20) < chunk.count { peak = max(peak, residentMemory()) }
        }
        let elapsed = ContinuousClock.now - started
        peak = max(peak, residentMemory())
        #expect(received >= total)
        #expect(peak - baseline < 64 << 20, "peak grew by \(peak - baseline) bytes")
        print("flood: \(received) bytes in \(elapsed), resident growth \((peak - baseline) >> 20) MiB")
        await finish(rig)
    }
}
