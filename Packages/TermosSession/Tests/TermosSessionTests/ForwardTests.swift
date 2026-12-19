import Foundation
import TermosSSH
import TermosStore
import Testing
@testable import TermosSession

@MainActor
struct ForwardTests {
    let clock = TestClock()

    @Test func unlockUsesCurrentForwardIntent() async throws {
        let transport = FakeTransport()
        let engine = engine(transport)
        let removed = Fixture.forward()
        let kept = Fixture.forward(rules: [ForwardRule(listenPort: 9999, destinationHost: "a", destinationPort: 80)])
        engine.forwards.start(removed)
        engine.forwards.start(kept)
        try #require(await eventually { active(engine, removed.id) != nil && active(engine, kept.id) != nil })

        engine.forwards.suspendAll()
        let updated = Fixture.forward(
            id: kept.id, rules: [ForwardRule(listenPort: 10000, destinationHost: "a", destinationPort: 80)])
        engine.forwards.sync([updated], asOf: engine.forwards.intentMark)
        engine.forwards.resumeSuspended()

        try #require(await eventually { active(engine, kept.id) != nil })
        #expect(active(engine, kept.id)?.values.first == 10000)
        #expect(engine.forwards.state(of: removed.id) == .inactive)
        await engine.shutdown(deadline: .seconds(1))
    }

    @Test func listenerReturnedAfterStopIsWithdrawn() async throws {
        let transport = FakeTransport()
        let engine = engine(transport)
        let session = engine.open(.host(Fixture.hostID))
        try #require(await eventually { session.state == .connected })
        let connection = try #require(transport.last)
        let entered = Locked(false)
        let released = Locked(false)
        let gate = Task { while !released.get() { try? await Task.sleep(for: .milliseconds(5)) } }
        connection.afterAddForward.set {
            entered.set(true)
            await gate.value
        }
        let forward = Fixture.forward()
        engine.forwards.start(forward)
        try #require(await eventually { entered.get() })
        engine.forwards.stop(forward.id)
        released.set(true)

        let installed = try #require(connection.forwards.get().first)
        #expect(await eventually { connection.cancelled.get().contains(installed) })
        #expect(engine.forwards.state(of: forward.id) == .inactive)
        #expect(connection.closed.get() == false)
        await engine.shutdown(deadline: .seconds(1))
    }

    @Test(arguments: [false, true])
    func aRestartWaitsUntilTheOldListenerIsWithdrawn(installing: Bool) async throws {
        let transport = FakeTransport()
        let engine = engine(transport)
        let session = engine.open(.host(Fixture.hostID))
        try #require(await eventually { session.state == .connected })
        let connection = try #require(transport.last)
        let released = Locked(false)
        let gate = Task { while !released.get() { try? await Task.sleep(for: .milliseconds(5)) } }
        // Holds back either the reply to the first listener or its withdrawal.
        if installing {
            connection.afterAddForward.set { if connection.forwards.get().count == 1 { await gate.value } }
        } else {
            connection.beforeCancelForward.set { await gate.value }
        }
        let forward = Fixture.forward()
        engine.forwards.start(forward)
        try #require(await eventually { connection.forwards.get().count == 1 })
        if !installing { try #require(await eventually { active(engine, forward.id) != nil }) }

        engine.forwards.stop(forward.id)
        engine.forwards.start(forward)
        try await Task.sleep(for: .milliseconds(100))
        #expect(connection.forwards.get().count == 1)
        released.set(true)

        try #require(await eventually { active(engine, forward.id) != nil })
        #expect(connection.forwards.get().count == 2)
        #expect(connection.cancelled.get().count == 1)
        await engine.shutdown(deadline: .seconds(1))
    }

    func engine(_ transport: FakeTransport) -> SessionEngine {
        SessionEngine(transport: transport, resolver: Fixture.resolver(), clock: clock)
    }

    func active(_ engine: SessionEngine, _ id: UUID) -> [UUID: Int]? {
        if case .active(let ports, _) = engine.forwards.state(of: id) { return ports }
        return nil
    }

    @Test("A forward listens and reports the allocated remote port")
    func activeWithAllocatedPort() async throws {
        let transport = FakeTransport()
        let engine = engine(transport)
        let rule = ForwardRule(bindAddress: "127.0.0.1", listenPort: 0, destinationHost: "localhost", destinationPort: 4000)
        let forward = Fixture.forward(kind: .remote, rules: [rule])
        engine.forwards.start(forward)
        #expect(await eventually { self.active(engine, forward.id) == [rule.id: 40123] })
        #expect(transport.last?.forwards.get() == [.remote(bind: .loopback, port: 0, host: "localhost", hostPort: 4000)])
    }

    @Test("A busy port fails with its reason and releases the connection")
    func portInUse() async throws {
        let transport = FakeTransport(busyPorts: [5601])
        let engine = engine(transport)
        let good = ForwardRule(listenPort: 8080, destinationHost: "a", destinationPort: 80)
        let busy = ForwardRule(listenPort: 5601, destinationHost: "b", destinationPort: 5601)
        let forward = Fixture.forward(rules: [good, busy])
        engine.forwards.start(forward)
        #expect(await eventually {
            engine.forwards.state(of: forward.id) == .failed(.rule(id: busy.id, reason: .localPortInUse, port: 5601))
        })
        #expect(await eventually { transport.last?.closed.get() == true })
        #expect(transport.last?.cancelled.get().count == 1)
        #expect(ForwardFailure.rule(id: busy.id, reason: .localPortInUse, port: 5601).messageKey
            == "ssh.error.forwardFailed.localPortInUse")
    }

    @Test("A forward reconnects after the connection is lost")
    func reconnects() async throws {
        let transport = FakeTransport()
        let engine = engine(transport)
        let forward = Fixture.forward(kind: .dynamic, rules: [ForwardRule(listenPort: 1080)])
        engine.forwards.start(forward)
        #expect(await eventually { self.active(engine, forward.id) != nil })
        transport.last?.lose()
        #expect(await eventually { transport.connectCount.get() == 2 && self.active(engine, forward.id) != nil })
        #expect(transport.last?.forwards.get() == [.dynamic(bind: .loopback, port: 1080)])
    }

    @Test("A forward gives up after its attempts, with growing delays")
    func reconnectGivesUp() async throws {
        let transport = FakeTransport()
        let engine = engine(transport)
        let forward = Fixture.forward()
        engine.forwards.start(forward)
        try #require(await eventually { self.active(engine, forward.id) != nil })
        let refused = SSHError.connectionRefused(endpoint: Fixture.hop.endpoint)
        for _ in 0..<ReconnectPolicy.forwards.maxAttempts { transport.enqueue(.fail(refused)) }
        transport.last?.lose()
        let gaveUp = ForwardState.failed(.connection(.reconnectGaveUp(refused)))
        #expect(await eventually { engine.forwards.state(of: forward.id) == gaveUp })
        #expect(clock.sleeps.get() == [1, 2, 4, 8, 16, 30].map(Duration.seconds))
        #expect(transport.connectCount.get() == 1 + ReconnectPolicy.forwards.maxAttempts)
    }

    @Test("A forward that needs trust waits for the user")
    func waitsForTrust() async throws {
        let transport = FakeTransport()
        transport.enqueue(.prompt(.hostKeyUnknown(endpoint: Fixture.hop.endpoint, keyType: "ED25519", fingerprint: "f"), expected: nil))
        let engine = engine(transport)
        let forward = Fixture.forward()
        engine.forwards.start(forward)
        #expect(await eventually {
            if case .waitingForUser(.hostKeyUnknown) = engine.forwards.state(of: forward.id) { return true }
            return false
        })
        try await Task.sleep(for: .milliseconds(50))
        #expect(transport.connections.get().isEmpty)
        engine.forwards.answer(.trust, for: forward.id)
        #expect(await eventually { self.active(engine, forward.id) != nil })
    }

    @Test("An initial connection failure is reported at once")
    func initialFailure() async throws {
        let transport = FakeTransport()
        let refused = SSHError.connectionRefused(endpoint: Fixture.hop.endpoint)
        transport.enqueue(.fail(refused))
        let engine = engine(transport)
        let forward = Fixture.forward()
        engine.forwards.start(forward)
        #expect(await eventually { engine.forwards.state(of: forward.id) == .failed(.connection(.ssh(refused))) })
        #expect(transport.connectCount.get() == 1)
    }

    @Test("Intent changes start and stop; sync restarts changed rules")
    func intentAndSync() async throws {
        let transport = FakeTransport()
        let engine = engine(transport)
        let id = UUID()
        engine.forwards.intentChanged(Fixture.forward(id: id))
        #expect(await eventually { self.active(engine, id) != nil })
        let changed = Fixture.forward(id: id, rules: [ForwardRule(listenPort: 9999, destinationHost: "x", destinationPort: 1)])
        engine.forwards.sync([changed], asOf: engine.forwards.intentMark)
        #expect(await eventually { self.active(engine, id)?.values.first == 9999 })
        engine.forwards.intentChanged(Fixture.forward(id: id, enabled: false))
        #expect(engine.forwards.state(of: id) == .inactive)
        engine.forwards.sync([], asOf: engine.forwards.intentMark)
        #expect(engine.forwards.states[id] == nil)
    }

    @Test("Records read before an intent change do not undo it")
    func staleRecordsDoNotStopAStartedForward() async throws {
        let engine = engine(FakeTransport())
        let id = UUID()
        let stale = engine.forwards.intentMark
        engine.forwards.intentChanged(Fixture.forward(id: id))
        engine.forwards.sync([Fixture.forward(id: id, enabled: false)], asOf: stale)
        engine.forwards.sync([], asOf: stale)
        #expect(await eventually { self.active(engine, id) != nil })
        engine.forwards.sync([Fixture.forward(id: id, enabled: false)], asOf: engine.forwards.intentMark)
        #expect(engine.forwards.state(of: id) == .inactive)
    }

    @Test("Launch restore follows the global setting and the per forward override")
    func launchPolicy() {
        let follow = Fixture.forward(autoStart: .followGlobal)
        let always = Fixture.forward(autoStart: .always)
        let never = Fixture.forward(autoStart: .never)
        let disabled = Fixture.forward(enabled: false, autoStart: .always)
        #expect(ForwardEngine.startsAtLaunch(follow, restoreAtLaunch: true))
        #expect(!ForwardEngine.startsAtLaunch(follow, restoreAtLaunch: false))
        #expect(ForwardEngine.startsAtLaunch(always, restoreAtLaunch: false))
        #expect(!ForwardEngine.startsAtLaunch(never, restoreAtLaunch: true))
        #expect(!ForwardEngine.startsAtLaunch(disabled, restoreAtLaunch: true))
    }

    @Test("Binds beyond loopback are marked")
    func exposure() {
        #expect(!ForwardEngine.exposesBeyondLoopback(Fixture.forward()))
        let lan = Fixture.forward(rules: [ForwardRule(bindAddress: "0.0.0.0", listenPort: 80, destinationHost: "a", destinationPort: 80)])
        #expect(ForwardEngine.exposesBeyondLoopback(lan))
        #expect(ForwardEngine.bind("localhost") == .loopback)
        #expect(ForwardEngine.bind("[::1]") == .address("::1"))
    }
}

struct PolicyTests {
    @Test("Delays double up to the cap and jitter only shortens")
    func delays() {
        let policy = ReconnectPolicy.sessions
        #expect(policy.delay(forAttempt: 1, random: 0) == .seconds(2))
        #expect(policy.delay(forAttempt: 2, random: 0) == .seconds(4))
        #expect(policy.delay(forAttempt: 10, random: 0) == .seconds(60))
        #expect(policy.delay(forAttempt: 1, random: 0.999) > .seconds(1.4))
        #expect(policy.delay(forAttempt: 1, random: 0.999) < .seconds(2))
    }

    @Test("A stable connection resets the attempt count")
    func stableReset() {
        var counter = BackoffCounter(policy: .sessions)
        let start = Date()
        _ = counter.next()
        _ = counter.next()
        counter.noteLoss(connectedSince: start, now: start.addingTimeInterval(10))
        #expect(counter.attempt == 2)
        counter.noteLoss(connectedSince: start, now: start.addingTimeInterval(61))
        #expect(counter.attempt == 0)
    }

    @Test("Trust and authentication failures are not retried")
    func retryable() {
        let endpoint = SSHEndpoint(host: "h", username: "u")
        #expect(ReconnectPolicy.isRetryable(.connectionLost))
        #expect(ReconnectPolicy.isRetryable(.timedOut(endpoint: endpoint)))
        #expect(!ReconnectPolicy.isRetryable(.authenticationFailed(endpoint: endpoint)))
        #expect(!ReconnectPolicy.isRetryable(.hostKeyChanged(endpoint: endpoint)))
        #expect(!ReconnectPolicy.isRetryable(.keyLoadFailed(.wrongPassphrase)))
    }

    @Test("OS names are cleaned and bounded")
    func osParse() {
        #expect(PlatformProbe.osName("Ubuntu 24.04.1 LTS\n") == "Ubuntu 24.04.1 LTS")
        #expect(PlatformProbe.osName("\u{1B}[31mx\n") == "[31mx")
        #expect(PlatformProbe.osName("\n") == nil)
    }

    @Test("Credentials keep saved secrets first and fall back to prompts")
    func credentials() {
        let host = HostSnapshot(
            id: UUID(), label: "a", hostname: "a", port: 22, folderID: nil, folderName: nil, identityID: UUID(),
            identityName: nil, usernameOverride: "", jumpHostID: nil, jumpHostLabel: nil, tint: nil, paletteID: nil,
            fontFamily: nil, fontSize: nil, startupCommand: "", aiVisible: false, detectedOS: "", sortIndex: 0,
            createdAt: Date(), lastConnectedAt: nil)
        let saved = HostConnectionSecrets(host: host, username: "u", password: "p", privateKey: nil, passphrase: nil)
        let password = StoreRouteResolver.credentials(kind: .password, secrets: saved, agentAvailable: false)
        #expect(password.count == 2)
        if case .password("p") = password[0] {} else { Issue.record("saved password first") }
        if case .none = password[1] {} else { Issue.record("prompt after saved password") }
        let bare = HostConnectionSecrets(host: host, username: "u", password: nil, privateKey: nil, passphrase: nil)
        let none = StoreRouteResolver.credentials(kind: nil, secrets: bare, agentAvailable: true)
        if case .agent = none[0], case .none = none[1] {} else { Issue.record("agent then prompt") }
    }
}
