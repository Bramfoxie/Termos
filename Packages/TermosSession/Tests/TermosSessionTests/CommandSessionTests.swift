import Foundation
import TermosSSH
import Testing
@testable import TermosSession

@MainActor
struct CommandSessionTests {
    let transport = FakeTransport()

    func engine() -> SessionEngine {
        SessionEngine(transport: transport, resolver: Fixture.resolver(), clock: TestClock())
    }

    @Test("A command runs with stdin and returns both streams and the exit status")
    func runs() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        #expect(session.state == .connected)
        let connection = try #require(transport.last)
        let stream = FakeExecStream(stdout: ["out\n"], stderr: ["err\n"], status: 3)
        connection.execHandler.set { _ in stream }
        let collected = Locked(Data())
        let status = try await session.run("make", stdin: Data("secret\n".utf8)) { chunk in
            collected.update { $0.append(chunk) }
        }
        #expect(status == 3)
        let text = String(decoding: collected.get(), as: UTF8.self)
        #expect(text.contains("out\n") && text.contains("err\n"))
        #expect(stream.stdin.get() == Data("secret\n".utf8))
        #expect(stream.inputClosed.get())
        #expect(connection.streams.get().map(\.command) == ["make"])
        session.close()
        #expect(await eventually { connection.closed.get() })
    }

    @Test("A command session shares the connection of a terminal session")
    func shares() async throws {
        let engine = engine()
        let terminal = engine.open(.host(Fixture.hostID))
        #expect(await eventually { terminal.state == .connected })
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        #expect(transport.connectCount.get() == 1)
        session.close()
        try await Task.sleep(for: .milliseconds(30))
        #expect(transport.last?.closed.get() == false)
        engine.close(terminal)
    }

    @Test func closingCommandSessionCancelsCommandsOnASharedConnection() async throws {
        let engine = engine()
        let terminal = engine.open(.host(Fixture.hostID))
        try #require(await eventually { terminal.state == .connected })
        let session = engine.commandSession(for: terminal.target)
        try await session.connect()
        let connection = try #require(transport.last)
        let stream = FakeExecStream(hold: true)
        connection.execHandler.set { _ in stream }
        let command = Task { try await session.run("true", stdin: nil) { _ in } }
        defer { stream.release() }
        try #require(await eventually { connection.streams.get().count == 1 })

        session.close()

        #expect(await eventually { stream.cancelled.get() })
        #expect(terminal.state == .connected)
        engine.close(terminal)
    }

    @Test("A changed host key fails the attempt without an answer")
    func changedKey() async throws {
        let engine = engine()
        let changed = SSHPrompt.hostKeyChanged(
            endpoint: Fixture.hop.endpoint, keyType: "ED25519", oldFingerprint: "old", newFingerprint: "new")
        transport.enqueue(.prompt(changed, expected: nil))
        let session = engine.commandSession(for: .host(Fixture.hostID))
        await #expect(throws: SessionFailure.ssh(.hostKeyChanged(endpoint: Fixture.hop.endpoint))) {
            try await session.connect()
        }
        #expect(session.state == .failed(.ssh(.hostKeyChanged(endpoint: Fixture.hop.endpoint))))
        #expect(transport.connections.get().isEmpty)
    }

    @Test("An unknown host key waits for the user and connects after trust")
    func unknownKey() async throws {
        let engine = engine()
        let unknown = SSHPrompt.hostKeyUnknown(endpoint: Fixture.hop.endpoint, keyType: "ED25519", fingerprint: "SHA256:abc")
        transport.enqueue(.prompt(unknown, expected: nil))
        let session = engine.commandSession(for: .host(Fixture.hostID))
        let connect = Task { try await session.connect() }
        #expect(await eventually {
            if case .waitingForUser(.hostKeyUnknown) = session.state { return true }
            return false
        })
        session.answer(.trust)
        try await connect.value
        #expect(session.state == .connected)
    }

    @Test("Cancelling the caller gives up an attempt that waits for the user")
    func cancelWhileWaiting() async throws {
        let engine = engine()
        let unknown = SSHPrompt.hostKeyUnknown(endpoint: Fixture.hop.endpoint, keyType: "ED25519", fingerprint: "SHA256:abc")
        transport.enqueue(.prompt(unknown, expected: nil))
        let session = engine.commandSession(for: .host(Fixture.hostID))
        let connect = Task { try await session.connect() }
        #expect(await eventually {
            if case .waitingForUser = session.state { return true }
            return false
        })
        connect.cancel()
        await #expect(throws: (any Error).self) { try await connect.value }
        #expect(!session.state.isOpen)
        #expect(transport.connections.get().isEmpty)
    }

    @Test("A lost connection fails the session and tells the owner")
    func lost() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        let lostCount = Locked(0)
        session.onLost = { _ in lostCount.update { $0 += 1 } }
        try await session.connect()
        transport.last?.lose()
        #expect(await eventually { lostCount.get() == 1 })
        #expect(session.state == .failed(.ssh(.connectionLost)))
        await #expect(throws: SSHError.connectionLost) {
            _ = try await session.run("true", stdin: nil) { _ in }
        }
    }

    @Test("Cancelling a running command ends it on the server")
    func cancelRun() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        let stream = FakeExecStream(hold: true)
        transport.last?.execHandler.set { _ in stream }
        let run = Task { try await session.run("sleep 100", stdin: nil) { _ in } }
        #expect(await eventually { !(self.transport.last?.streams.get().isEmpty ?? true) })
        run.cancel()
        await #expect(throws: (any Error).self) { _ = try await run.value }
        #expect(await eventually { stream.cancelled.get() })
    }

    @Test("SFTP opens on the session's connection")
    func files() async throws {
        transport.sftp.set(FakeSFTPServer())
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        let client = try await session.openFiles()
        _ = try await client.realpath(".")
        await client.close()
        #expect(transport.last?.subsystems.get().count == 1)
    }
}
