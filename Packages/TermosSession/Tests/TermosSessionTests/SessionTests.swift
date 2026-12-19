import Foundation
import TermosSSH
import TermosStore
import Testing
@testable import TermosSession

@MainActor
struct SessionTests {
    let transport = FakeTransport()
    let clock = TestClock()
    let saver = FakeSaver()

    func engine(resolver: FakeResolver = Fixture.resolver()) -> SessionEngine {
        SessionEngine(transport: transport, resolver: resolver, saver: saver, clock: clock)
    }

    @Test("A session connects, shows shell output and sends input")
    func connects() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let shell = try #require(transport.last?.shells.get().first)
        shell.push("hello\r\n")
        let chunk = try await session.io.read()
        #expect(chunk == Data("hello\r\n".utf8))
        try await session.io.write(Data("ls\n".utf8))
        #expect(shell.writtenText == "ls\n")
        #expect(session.title == "api-eu-1")
        #expect(session.connectedAt == clock.now)
        engine.close(session)
        #expect(await eventually { self.transport.last?.closed.get() == true })
    }

    @Test("Reads pull from the shell only when the terminal asks")
    func backpressure() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let shell = try #require(transport.last?.shells.get().first)
        for index in 0..<5 { shell.push("chunk \(index)") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(shell.reads.get() == 0)
        _ = try await session.io.read()
        _ = try await session.io.read()
        #expect(shell.reads.get() == 2)
        engine.close(session)
    }

    @Test("Two sessions and a forward on one route share one connection")
    func sharing() async throws {
        let engine = engine()
        let first = engine.open(.host(Fixture.hostID))
        let second = engine.open(.host(Fixture.hostID))
        engine.forwards.start(Fixture.forward())
        #expect(await eventually { first.state == .connected && second.state == .connected })
        #expect(await eventually {
            if case .active = engine.forwards.states.values.first { return true }
            return false
        })
        #expect(transport.connectCount.get() == 1)
        #expect(transport.last?.shells.get().count == 2)
        engine.close(first)
        engine.close(second)
        try await Task.sleep(for: .milliseconds(30))
        #expect(transport.last?.closed.get() == false)
        engine.forwards.stopAll()
        #expect(await eventually { self.transport.last?.closed.get() == true })
    }

    @Test("Sessions joining a connect in flight see the same prompt")
    func joinedPrompt() async throws {
        let prompt = SSHPrompt.hostKeyUnknown(endpoint: Fixture.hop.endpoint, keyType: "ED25519", fingerprint: "SHA256:abc")
        transport.enqueue(.prompt(prompt, expected: nil))
        let engine = engine()
        let first = engine.open(.host(Fixture.hostID))
        let second = engine.open(.host(Fixture.hostID))
        #expect(await eventually { first.prompt != nil && second.prompt != nil })
        guard case .hostKeyUnknown(let hop, let type, let fingerprint) = first.prompt else {
            Issue.record("expected a host key prompt")
            return
        }
        #expect(hop == Fixture.hop && type == "ED25519" && fingerprint == "SHA256:abc")
        second.answer(.trust)
        #expect(await eventually { first.state == .connected && second.state == .connected })
        #expect(transport.connectCount.get() == 1)
    }

    @Test("A late probe failure does not drop the connection that replaced the probed one")
    func lateProbeKeepsReplacement() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let old = try #require(transport.last)
        let released = Locked(false)
        let gate = Task { while !released.get() { try? await Task.sleep(for: .milliseconds(5)) } }
        old.beforeExec.set { await gate.value }
        let probe = Task { await engine.pool.probeAll(timeout: 5) }
        try await Task.sleep(for: .milliseconds(20))
        old.lose()
        #expect(await eventually { session.state == .connected && self.transport.connectCount.get() == 2 })
        let replacement = try #require(transport.last)

        released.set(true)
        await probe.value

        #expect(replacement.closed.get() == false)
        #expect(session.state == .connected)
        #expect(transport.connectCount.get() == 2)
        engine.close(session)
    }

    @Test("The liveness probe runs a command that cmd.exe and PowerShell also know")
    func livenessProbeCommand() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let connection = try #require(transport.last)
        await engine.pool.probeAll(timeout: 5)
        #expect(connection.execs.get().map(\.command).contains("exit 0"))
        #expect(!connection.execs.get().map(\.command).contains("true"))
        #expect(session.state == .connected)
        engine.close(session)
    }

    @Test("An answer to an earlier prompt does not answer the next one")
    func staleAnswerIsDropped() async throws {
        let firstKey = SSHPrompt.hostKeyUnknown(endpoint: Fixture.hop.endpoint, keyType: "ED25519", fingerprint: "SHA256:one")
        let secondKey = SSHPrompt.hostKeyUnknown(endpoint: Fixture.hop.endpoint, keyType: "ED25519", fingerprint: "SHA256:two")
        transport.enqueue(.prompts([firstKey, secondKey], expected: nil))
        let engine = engine()
        let first = engine.open(.host(Fixture.hostID))
        let second = engine.open(.host(Fixture.hostID))
        #expect(await eventually { first.prompt != nil && second.prompt != nil })
        let shown = try #require(second.prompt)
        first.answer(.trust, to: shown)
        #expect(await eventually {
            if case .hostKeyUnknown(_, _, "SHA256:two") = first.prompt, first.prompt == second.prompt { return true }
            return false
        })
        second.answer(.trust, to: shown)
        engine.pool.answer(.trust, to: shown, key: try #require(first.route?.key))
        try await Task.sleep(for: .milliseconds(50))
        #expect(first.state != .connected)
        let current = try #require(first.prompt)
        first.answer(.trust, to: current)
        #expect(await eventually { first.state == .connected && second.state == .connected })
    }

    @Test("A rejected host key fails without retrying")
    func rejectedHostKey() async throws {
        transport.enqueue(.prompt(.hostKeyUnknown(endpoint: Fixture.hop.endpoint, keyType: "ED25519", fingerprint: "x"), expected: nil))
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.prompt != nil })
        session.answer(.reject)
        #expect(await eventually { session.state == .failed(.ssh(.hostKeyRejected(endpoint: Fixture.hop.endpoint))) })
        #expect(transport.connectCount.get() == 1)
    }

    @Test("A failed attempt records the hop it stopped at")
    func failureNamesTheHop() async throws {
        let timeout = SSHError.timedOut(endpoint: Fixture.hop.endpoint)
        transport.enqueue(.fail(timeout))
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .failed(.ssh(timeout)) })
        #expect(session.failedAt?.hops == [Fixture.hop])
        #expect(session.failedAt?.activeHop == 0)
        session.retry()
        #expect(await eventually { session.state == .connected })
        #expect(session.failedAt == nil)
    }

    @Test("The stop of a failure is the hop the error names, else the active hop")
    func failureStop() {
        let jump = RouteHop(name: "bastion", endpoint: SSHEndpoint(host: "b", username: "u"))
        let hops = [jump, Fixture.hop]
        let start = SessionState.connecting(ConnectProgress(hops: hops))
        let working = SessionState.connecting(ConnectProgress(hops: hops, phase: .authenticating, activeHop: 1))
        #expect(Session.stop(of: .ssh(.timedOut(endpoint: Fixture.hop.endpoint)), in: start)?.activeHop == 1)
        #expect(Session.stop(of: .ssh(.timedOut(endpoint: jump.endpoint)), in: working)?.activeHop == 0)
        #expect(Session.stop(of: .ssh(.dnsFailure(host: "b")), in: working)?.activeHop == 0)
        let proxy = SessionFailure.ssh(.proxyFailed(jump: jump.endpoint, target: Fixture.hop.endpoint))
        #expect(Session.stop(of: proxy, in: start)?.activeHop == 1)
        #expect(Session.stop(of: .ssh(.connectionLost), in: working)?.activeHop == 1)
        #expect(Session.stop(of: .ssh(.connectionLost), in: start)?.activeHop == 0)
        let asking = SessionState.waitingForUser(.other(text: "?"), ConnectProgress(hops: hops, activeHop: 0))
        #expect(Session.stop(of: .ssh(.authenticationFailed(endpoint: jump.endpoint)), in: asking)?.activeHop == 0)
        #expect(Session.stop(of: .hostNotFound, in: working) == nil)
        #expect(Session.stop(of: .ssh(.connectionLost), in: .connected) == nil)
        #expect(Session.stop(of: .ssh(.connectionLost), in: .connecting(ConnectProgress(hops: []))) == nil)
    }

    @Test("A typed password is saved only after the connection succeeds")
    func savesPassword() async throws {
        let prompt = SSHPrompt.passwordAttempt(endpoint: Fixture.hop.endpoint, hop: 0, attempt: 1)
        transport.enqueue(.prompt(prompt, expected: "right"), .prompt(prompt, expected: "right"))
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.prompt == .password(hop: Fixture.hop, canSave: true) })
        session.answer(.secret("wrong", save: true))
        #expect(await eventually { session.secretRejected && session.prompt != nil })
        #expect(saver.saved.get().isEmpty)
        session.answer(.secret("right", save: true))
        #expect(await eventually { session.state == .connected })
        #expect(await eventually { self.saver.saved.get().count == 1 })
        #expect(saver.saved.get().first?.0 == .password("right"))
        #expect(saver.saved.get().first?.1 == .host(Fixture.hostID))
    }

    @Test("A repeated password prompt carries its attempt")
    func passwordAttempt() async throws {
        let prompt = SSHPrompt.passwordAttempt(endpoint: Fixture.hop.endpoint, hop: 0, attempt: 2)
        transport.enqueue(.prompt(prompt, expected: "right"))
        let session = engine().open(.host(Fixture.hostID))
        #expect(await eventually { session.prompt == .password(hop: Fixture.hop, canSave: true, attempt: 2) })
        session.answer(.secret("right", save: false))
        #expect(await eventually { session.state == .connected })
    }

    @Test("A passphrase typed for one credential unlocks the same key for the next")
    func passphraseReuse() async throws {
        let endpoint = Fixture.hop.endpoint
        let first = SSHPrompt.keyPassphrase(endpoint: endpoint, hop: 0, credential: 0, fingerprint: "SHA256:k")
        let second = SSHPrompt.keyPassphrase(endpoint: endpoint, hop: 0, credential: 1, fingerprint: "SHA256:k")
        transport.enqueue(.prompts([first, second], expected: "pp"))
        let session = engine().open(.host(Fixture.hostID))
        // The hop logs in with a password, so it has no key that could keep the passphrase.
        #expect(await eventually { session.prompt == .passphrase(hop: Fixture.hop, keyDescription: "", canSave: false, fingerprint: "SHA256:k") })
        session.answer(.secret("pp", save: false))
        #expect(await eventually { session.state == .connected })
    }

    @Test("A passphrase saved from the prompt goes to the hop's key")
    func savesPassphraseToTheKey() async throws {
        let keyID = UUID()
        var hop = Fixture.hop
        hop.authMethod = .key
        hop.keyID = keyID
        let prompt = SSHPrompt.keyPassphrase(endpoint: hop.endpoint, hop: 0, credential: 0, fingerprint: "SHA256:k")
        transport.enqueue(.prompt(prompt, expected: "pp"))
        let session = engine(resolver: FakeResolver([.host(Fixture.hostID): ConnectionRoute(hops: [hop])])).open(.host(Fixture.hostID))
        #expect(await eventually { session.prompt == .passphrase(hop: hop, keyDescription: "", canSave: true, fingerprint: "SHA256:k") })
        session.answer(.secret("pp", save: true))
        #expect(await eventually { session.state == .connected })
        #expect(await eventually { self.saver.saved.get().count == 1 })
        #expect(saver.saved.get().first?.0 == .passphrase("pp"))
        #expect(saver.saved.get().first?.1 == .key(keyID))
    }

    @Test("A credential that asks for its passphrase again is asked the user")
    func passphraseRetry() async throws {
        let prompt = SSHPrompt.keyPassphrase(endpoint: Fixture.hop.endpoint, hop: 0, credential: 0, fingerprint: "SHA256:k")
        transport.enqueue(.prompts([prompt, prompt], expected: "pp"))
        let session = engine().open(.host(Fixture.hostID))
        #expect(await eventually { session.prompt != nil })
        session.answer(.secret("pp", save: false))
        #expect(await eventually { session.prompt != nil })
        #expect(session.state != .connected)
        session.answer(.secret("pp", save: false))
        #expect(await eventually { session.state == .connected })
    }

    @Test("Hop progress from the transport marks the active hop")
    func hopProgress() {
        let jump = RouteHop(name: "bastion", endpoint: SSHEndpoint(host: "b", username: "u"))
        let attempt = ConnectAttempt(route: ConnectionRoute(hops: [jump, Fixture.hop]))
        attempt.noteState(.authenticatingHop(SSHHopProgress(index: 1, count: 2, endpoint: Fixture.hop.endpoint)))
        #expect(attempt.progress.activeHop == 1)
        #expect(attempt.progress.phase == .authenticating)
        attempt.noteState(.authenticatingHop(SSHHopProgress(index: 5, count: 2, endpoint: Fixture.hop.endpoint)))
        #expect(attempt.progress.activeHop == 1)
    }

    @Test("A key trusted before a mistyped password is not asked again")
    func trustedKeySurvivesRetry() async throws {
        let key = SSHPrompt.hostKeyUnknown(endpoint: Fixture.hop.endpoint, keyType: "ED25519", fingerprint: "SHA256:abc")
        let password = SSHPrompt.passwordAttempt(endpoint: Fixture.hop.endpoint, hop: 0, attempt: 1)
        transport.enqueue(.prompts([key, password], expected: "right"), .prompts([key, password], expected: "right"))
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.prompt?.isHostKey == true })
        session.answer(.trust)
        #expect(await eventually { if case .password = session.prompt { true } else { false } })
        session.answer(.secret("wrong", save: false))
        #expect(await eventually { session.secretRejected && session.prompt != nil })
        #expect(session.prompt?.isHostKey == false)
        session.answer(.secret("right", save: false))
        #expect(await eventually { session.state == .connected })
    }

    @Test("A lost connection reconnects in the same terminal and prints markers")
    func reconnects() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let io = session.io
        let firstConnection = try #require(transport.last)
        firstConnection.lose()
        #expect(await eventually { session.state == .connected && self.transport.connectCount.get() == 2 })
        #expect(session.io === io)
        #expect(session.reconnectCount == 1)
        let lost = String(decoding: try #require(try await io.read()), as: UTF8.self)
        let back = String(decoding: try #require(try await io.read()), as: UTF8.self)
        #expect(lost.contains("Connection lost"))
        #expect(back.contains("Reconnected"))
        let shell = try #require(transport.last?.shells.get().first)
        try await io.write(Data("x".utf8))
        #expect(shell.writtenText == "x")
        #expect(clock.sleeps.get() == [ReconnectPolicy.sessions.delay(forAttempt: 1, random: 0)])
    }

    @Test("Shutdown returns at its deadline when a connection does not close")
    func shutdownDeadline() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let connection = try #require(transport.last)
        connection.hangsOnClose.set(true)
        defer { connection.hangsOnClose.set(false) }
        let start = ContinuousClock.now
        await engine.shutdown(deadline: .milliseconds(200))
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test("A shell that dies with its connection counts as one loss")
    func deadShellCountsOnce() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let io = session.io
        let connection = try #require(transport.last)
        connection.alive.set(false)
        try #require(connection.shells.get().first).exit(255)
        let lost = String(decoding: try #require(try await io.read()), as: UTF8.self)
        #expect(await eventually { session.state == .connected && self.transport.connectCount.get() == 2 })
        let back = String(decoding: try #require(try await io.read()), as: UTF8.self)
        #expect(lost.contains("Connection lost"))
        #expect(back.contains("Reconnected"))
        #expect(clock.sleeps.get() == [ReconnectPolicy.sessions.delay(forAttempt: 1, random: 0)])
    }

    @Test("Declining a password prompt ends that session's attempt only")
    func declinedPassword() async throws {
        transport.enqueue(.prompt(.passwordAttempt(endpoint: Fixture.hop.endpoint, hop: 0, attempt: 1), expected: "right"))
        let engine = engine()
        let first = engine.open(.host(Fixture.hostID))
        let second = engine.open(.host(Fixture.hostID))
        #expect(await eventually { first.prompt != nil && second.prompt != nil })
        first.answer(.reject)
        #expect(first.state == .disconnected(.disconnected))
        #expect(second.prompt != nil)
        second.answer(.secret("right", save: false))
        #expect(await eventually { second.state == .connected })
        #expect(first.state == .disconnected(.disconnected))
        #expect(transport.connectCount.get() == 1)
    }

    @Test("Reconnection stops at an authentication failure")
    func reconnectStopsOnAuth() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        transport.enqueue(.fail(.authenticationFailed(endpoint: Fixture.hop.endpoint)))
        transport.last?.lose()
        #expect(await eventually { session.state == .failed(.ssh(.authenticationFailed(endpoint: Fixture.hop.endpoint))) })
        #expect(transport.connectCount.get() == 2)
    }

    @Test("Reconnection gives up after the last attempt")
    func reconnectGivesUp() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let refused = SSHError.connectionRefused(endpoint: Fixture.hop.endpoint)
        for _ in 0..<ReconnectPolicy.sessions.maxAttempts { transport.enqueue(.fail(refused)) }
        transport.last?.lose()
        #expect(await eventually { session.state == .failed(.reconnectGaveUp(refused)) })
        #expect(transport.connectCount.get() == 1 + ReconnectPolicy.sessions.maxAttempts)
        #expect(clock.sleeps.get() == [2, 4, 8, 16, 32, 60, 60, 60].map(Duration.seconds))
    }

    @Test("A host key prompt during reconnection waits for the user")
    func reconnectNeverTrustsAlone() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let changed = SSHPrompt.hostKeyChanged(endpoint: Fixture.hop.endpoint, keyType: "ED25519", oldFingerprint: "old", newFingerprint: "new")
        transport.enqueue(.prompt(changed, expected: nil))
        transport.last?.lose()
        #expect(await eventually {
            if case .waitingForUser(.hostKeyChanged, _) = session.state { return true }
            return false
        })
        try await Task.sleep(for: .milliseconds(50))
        #expect(transport.connectCount.get() == 2)
        session.answer(.reject)
        #expect(await eventually { session.state == .failed(.ssh(.hostKeyChanged(endpoint: Fixture.hop.endpoint))) })
    }

    /// Opens a session, types `typed` into its shell and returns after the shell is attached.
    private func connected(
        _ engine: SessionEngine, typing typed: String? = nil
    ) async throws -> (session: Session, shell: FakeShell, reader: Task<Void, Never>) {
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let reader = Task { while (try? await session.io.read()) != nil {} }
        let shell = try #require(transport.last?.shells.get().last)
        if let typed { try await session.io.write(Data(typed.utf8)) }
        return (session, shell, reader)
    }

    @Test("A shell the user ended closes the tab whatever the status", arguments: [
        (0, nil), (1, nil), (3, nil), (127, nil),
        (255, SSHShellEnd?.some(.exited(255))), (255, .some(.status(255))),
    ] as [(Int32, SSHShellEnd?)])
    func userEndedShellClosesTab(status: Int32, end: SSHShellEnd?) async throws {
        let engine = engine()
        var finished: [UUID] = []
        engine.onSessionFinished = { finished.append($0.id) }
        let (session, shell, reader) = try await connected(engine, typing: "exit\n")
        defer { reader.cancel() }
        shell.exit(status, end: end)
        #expect(await eventually { finished == [session.id] })
        #expect(session.state == .disconnected(.exited(status: status)))
        #expect(engine.sessions.isEmpty)
    }

    @Test("Ctrl+D closes the tab the same way")
    func controlDClosesTab() async throws {
        let engine = engine()
        var finished: [UUID] = []
        engine.onSessionFinished = { finished.append($0.id) }
        let (session, shell, reader) = try await connected(engine, typing: "\u{04}")
        defer { reader.cancel() }
        shell.exit(1)
        #expect(await eventually { finished == [session.id] })
    }

    @Test("A shell that ended with nothing typed keeps its card, even with status 0", arguments: [0, 1, 126, 255] as [Int32])
    func untypedExitKeepsCard(status: Int32) async throws {
        let engine = engine()
        var finished: [UUID] = []
        engine.onSessionFinished = { finished.append($0.id) }
        let (session, shell, reader) = try await connected(engine)
        defer { reader.cancel() }
        shell.exit(status, end: status == 255 ? .exited(255) : nil)
        #expect(await eventually { session.state == .disconnected(.exited(status: status)) })
        #expect(finished.isEmpty)
        #expect(engine.sessions.count == 1)
    }

    @Test("Text the session sends itself does not count as the user typing")
    func startupCommandIsNotTyping() async throws {
        let engine = engine()
        var finished: [UUID] = []
        engine.onSessionFinished = { finished.append($0.id) }
        let (session, shell, reader) = try await connected(engine)
        defer { reader.cancel() }
        try await shell.write(Data("exit\n".utf8))
        shell.exit(0)
        #expect(await eventually { session.state == .disconnected(.exited(status: 0)) })
        #expect(finished.isEmpty)
    }

    @Test("Typing in an earlier shell does not count for the shell that replaced it")
    func typingBelongsToOneShell() async throws {
        let engine = engine()
        var finished: [UUID] = []
        engine.onSessionFinished = { finished.append($0.id) }
        let (session, first, reader) = try await connected(engine, typing: "ls\n")
        defer { reader.cancel() }
        transport.last?.alive.set(false)
        first.exit(255)
        #expect(await eventually { session.state == .connected && self.transport.connectCount.get() == 2 })
        let second = try #require(transport.last?.shells.get().last)
        second.exit(0)
        #expect(await eventually { session.state == .disconnected(.exited(status: 0)) })
        #expect(finished.isEmpty)
    }

    @Test("A shell the server killed keeps its card while the connection answers")
    func killedShellKeepsCard() async throws {
        let engine = engine()
        var finished: [UUID] = []
        engine.onSessionFinished = { finished.append($0.id) }
        let (session, shell, reader) = try await connected(engine, typing: "sleep 100\n")
        defer { reader.cancel() }
        shell.exit(255, end: .terminated)
        #expect(await eventually { session.state == .disconnected(.exited(status: 255)) })
        #expect(finished.isEmpty)
    }

    @Test("A shell that ended without a status because the connection died reconnects")
    func terminatedWithDeadConnectionReconnects() async throws {
        let engine = engine()
        var finished: [UUID] = []
        engine.onSessionFinished = { finished.append($0.id) }
        let (session, shell, reader) = try await connected(engine, typing: "ls\n")
        defer { reader.cancel() }
        transport.last?.alive.set(false)
        shell.exit(255, end: .terminated)
        #expect(await eventually { session.state == .connected && self.transport.connectCount.get() == 2 })
        #expect(finished.isEmpty)
    }

    @Test("Status 255 with a dead connection is a loss even after typing")
    func status255WithDeadConnectionReconnects() async throws {
        let engine = engine()
        var finished: [UUID] = []
        engine.onSessionFinished = { finished.append($0.id) }
        let (session, shell, reader) = try await connected(engine, typing: "ls\n")
        defer { reader.cancel() }
        transport.last?.alive.set(false)
        shell.exit(255)
        #expect(await eventually { session.state == .connected && self.transport.connectCount.get() == 2 })
        #expect(finished.isEmpty)
    }

    @Test("A shell whose exit cannot be read in time is told apart by the connection")
    func unreadableExitStatus() async throws {
        let engine = engine()
        var finished: [UUID] = []
        engine.onSessionFinished = { finished.append($0.id) }
        let (session, shell, reader) = try await connected(engine, typing: "exit\n")
        defer { reader.cancel() }
        shell.hangsOnEnd.set(true)
        shell.exit(0)
        #expect(await eventually(timeout: .seconds(8)) { session.state == .disconnected(.exited(status: -1)) })
        #expect(finished == [session.id])
    }

    @Test("Screen lock disconnects sessions and stops forwards when enabled")
    func screenLock() async throws {
        let engine = engine()
        let events = FakeEvents()
        engine.disconnectsOnLock = { true }
        engine.observe(events)
        let session = engine.open(.host(Fixture.hostID))
        let forward = Fixture.forward()
        engine.forwards.start(forward)
        #expect(await eventually { session.state == .connected && engine.forwards.state(of: forward.id).isRunning })
        #expect(await eventually {
            if case .active = engine.forwards.state(of: forward.id) { return true }
            return false
        })
        events.send(.screenLocked)
        #expect(session.state == .disconnected(.screenLocked))
        #expect(engine.forwards.state(of: forward.id) == .inactive)
        events.send(.screenUnlocked)
        #expect(await eventually {
            if case .active = engine.forwards.state(of: forward.id) { return true }
            return false
        })
        session.retry()
        #expect(await eventually { session.state == .connected })
        await engine.shutdown(deadline: .seconds(1))
        #expect(transport.connections.get().allSatisfy { $0.closed.get() })
    }

    @Test("A deleted host fails with hostNotFound")
    func missingHost() async throws {
        let engine = engine(resolver: FakeResolver([:]))
        let session = engine.open(.host(UUID()))
        #expect(await eventually { session.state == .failed(.hostNotFound) })
    }

    @Test("Clear and markers are delivered while a shell read waits")
    func injectionInterruptsRead() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let reader = Task { try await session.io.read() }
        try await Task.sleep(for: .milliseconds(30))
        session.io.inject(Data("marker".utf8))
        let value = try await reader.value
        #expect(value == Data("marker".utf8))
        let shell = try #require(transport.last?.shells.get().first)
        shell.push("after")
        #expect(try await session.io.read() == Data("after".utf8))
        #expect(shell.cancelledReads.get() == 0)
        engine.close(session)
    }

    @Test("Replacing the shell cancels its pending read")
    func detachCancelsRead() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let shell = try #require(transport.last?.shells.get().first)
        let reader = Task { try await session.io.read() }
        try await Task.sleep(for: .milliseconds(30))
        session.io.detach()
        session.io.inject(Data("marker".utf8))
        #expect(try await reader.value == Data("marker".utf8))
        #expect(await eventually { shell.closed.get() })
        #expect(await eventually { shell.cancelledReads.get() == 1 })
        engine.close(session)
    }

    @Test("A cancelled terminal read cancels the shell read without ending the shell")
    func cancelledReadKeepsShell() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let shell = try #require(transport.last?.shells.get().first)
        let reader = Task { try await session.io.read() }
        try await Task.sleep(for: .milliseconds(30))
        reader.cancel()
        await #expect(throws: CancellationError.self) { try await reader.value }
        #expect(await eventually { shell.cancelledReads.get() == 1 })
        shell.push("after")
        #expect(try await session.io.read() == Data("after".utf8))
        #expect(session.state == .connected)
        engine.close(session)
    }

    @Test("A failed shell write reaches the terminal")
    func writeFailureThrows() async throws {
        let engine = engine()
        let session = engine.open(.host(Fixture.hostID))
        #expect(await eventually { session.state == .connected })
        let shell = try #require(transport.last?.shells.get().first)
        shell.failWrites.update { $0 = true }
        await #expect(throws: (any Error).self) { try await session.io.write(Data("ls\n".utf8)) }
        session.io.detach()
        try await session.io.write(Data("dropped".utf8))
        engine.close(session)
    }
}

@MainActor
struct HostRecordTests {
    @Test func credentialsRejectAnEditedEndpointOrLogin() async throws {
        let container = try makeStoreContainer(inMemory: true)
        let secrets = InMemorySecretStore()
        let hosts = LiveHostRepository(container: container, secretStore: secrets)
        let keys = LiveKeyRepository(container: container, secretStore: secrets)
        let host = try await hosts.create(NewHost(
            label: "host", hostname: "10.0.0.1", username: "deploy", authMethod: .password, password: "one"))
        let resolver = StoreRouteResolver(hosts: hosts)
        let route = try await resolver.route(for: .host(host.id))
        #expect(route.target.authMethod == .password)
        var edit = HostEdit(host)
        edit.hostname = "10.0.0.2"
        _ = try await hosts.update(host.id, edit)
        await #expect(throws: SessionFailure.secretsUnavailable) {
            _ = try await resolver.credentials(for: route.target)
        }

        let key = try await keys.create(NewKey(name: "k", privateKey: PrivateKeyInput(
            text: "pem", keyInfo: ImportedKey(isEncrypted: false, keyType: "ED25519", fingerprint: "SHA256:k"))))
        let keyed = try await resolver.route(for: .host(host.id))
        edit = HostEdit(try await hosts.get(host.id))
        edit.authMethod = .key
        edit.keyID = key.id
        _ = try await hosts.update(host.id, edit)
        await #expect(throws: SessionFailure.secretsUnavailable) {
            _ = try await resolver.credentials(for: keyed.target)
        }
        let current = try await resolver.route(for: .host(host.id))
        #expect(current.target.keyID == key.id)
        #expect(current.key != keyed.key)
    }

    @Test func twoHostsWithTheirOwnPasswordsNeverShareAConnection() async throws {
        let container = try makeStoreContainer(inMemory: true)
        let hosts = LiveHostRepository(container: container, secretStore: InMemorySecretStore())
        let first = try await hosts.create(NewHost(
            label: "a", hostname: "10.0.0.1", username: "root", authMethod: .password, password: "one"))
        let second = try await hosts.create(NewHost(
            label: "b", hostname: "10.0.0.1", username: "root", authMethod: .password, password: "two"))
        let resolver = StoreRouteResolver(hosts: hosts, agentSocket: nil, localUser: "tester")
        let routes = try await [resolver.route(for: .host(first.id)), resolver.route(for: .host(second.id))]
        #expect(routes[0].key != routes[1].key)
        let credentials = try await resolver.credentials(for: routes[1].target)
        if case .password("two") = credentials.first {} else { Issue.record("own password first") }
    }

    @Test func deniedSecretReadIsToldApartFromAnUnreadableOne() async throws {
        let container = try makeStoreContainer(inMemory: true)
        let secrets = DenyingSecretStore()
        let hosts = LiveHostRepository(container: container, secretStore: secrets)
        let host = try await hosts.create(NewHost(
            label: "host", hostname: "10.0.0.1", username: "deploy", authMethod: .password, password: "one"))
        let resolver = StoreRouteResolver(hosts: hosts)
        let route = try await resolver.route(for: .host(host.id))
        secrets.denies.set(true)

        await #expect(throws: SessionFailure.secretAccessDenied) {
            _ = try await resolver.credentials(for: route.target)
        }
    }

    @Test func theStoreSaverWritesAPasswordToItsHostAndAPassphraseToItsKey() async throws {
        let container = try makeStoreContainer(inMemory: true)
        let secrets = InMemorySecretStore()
        let hosts = LiveHostRepository(container: container, secretStore: secrets)
        let keys = LiveKeyRepository(container: container, secretStore: secrets)
        let saver = StoreSecretSaver(hosts: hosts, keys: keys)
        let host = try await hosts.create(NewHost(label: "a", hostname: "10.0.0.1", username: "root", authMethod: .password))
        let agent = try await hosts.create(NewHost(label: "b", hostname: "10.0.0.2", authMethod: .agent))
        let key = try await keys.create(NewKey(name: "k", privateKey: PrivateKeyInput(
            text: "pem", keyInfo: ImportedKey(isEncrypted: true, keyType: "ED25519", fingerprint: "SHA256:k"))))
        try await saver.save(.password("typed"), to: .host(host.id))
        try await saver.save(.password("ignored"), to: .host(agent.id))
        try await saver.save(.passphrase("phrase"), to: .key(key.id))
        #expect(try await hosts.password(for: host.id) == "typed")
        #expect(try await hosts.get(agent.id).hasPassword == false)
        #expect(try await keys.passphrase(for: key.id) == "phrase")
        #expect(try secrets.listReferences().count == 3)
    }

    @Test func aHostWithoutAUserLogsInAsTheLocalUser() async throws {
        let container = try makeStoreContainer(inMemory: true)
        let hosts = LiveHostRepository(container: container, secretStore: InMemorySecretStore())
        let host = try await hosts.create(NewHost(label: "host", hostname: "10.0.0.1"))
        let resolver = StoreRouteResolver(hosts: hosts, agentSocket: nil, localUser: "tester")

        let route = try await resolver.route(for: .host(host.id))
        #expect(route.target.authMethod == .ask)
        #expect(route.target.keyID == nil)
        #expect(route.target.endpoint.username == "tester")
    }

    @Test("A connection stores its time and the detected OS and reports both")
    func recordsConnection() async throws {
        let container = try makeStoreContainer(inMemory: true)
        let hosts = LiveHostRepository(container: container, secretStore: InMemorySecretStore())
        let host = try await hosts.create(NewHost(id: Fixture.hostID, label: "api-eu-1", hostname: "10.0.4.12"))
        let engine = SessionEngine(transport: FakeTransport(), resolver: Fixture.resolver(), hosts: hosts, clock: TestClock())
        let reports = Locked(0)
        engine.onHostRecordChanged = { _ in reports.update { $0 += 1 } }
        let session = engine.open(.host(host.id))
        #expect(await eventually { reports.get() == 2 })
        let stored = try await hosts.get(host.id)
        #expect(stored.lastConnectedAt != nil)
        #expect(stored.detectedOS == "Fake OS 1.0")
        #expect(session.detectedOS == "Fake OS 1.0")
        engine.close(session)
    }
}

/// Holds secrets in memory and refuses reads while `denies` is set, as a login Keychain whose
/// access prompt was declined.
final class DenyingSecretStore: SecretStore, @unchecked Sendable {
    let denies = Locked(false)
    private let base = InMemorySecretStore()

    func save(_ secret: String, ref: UUID) throws -> UUID { try base.save(secret, ref: ref) }

    func load(_ ref: UUID) throws -> String? {
        if denies.get() { throw StoreError.secretAccessDenied }
        return try base.load(ref)
    }

    func delete(_ ref: UUID) throws { try base.delete(ref) }
    func listReferences() throws -> Set<UUID> { try base.listReferences() }
    func creationDate(of ref: UUID) throws -> Date? { try base.creationDate(of: ref) }
}

