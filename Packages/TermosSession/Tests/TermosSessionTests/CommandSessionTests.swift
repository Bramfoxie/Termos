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

    @Test("A command runs under the /bin/sh wrapper and returns both streams and the exit status")
    func runs() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        #expect(session.state == .connected)
        let connection = try #require(transport.last)
        let stream = FakeExecStream(stdout: ["out\n"], stderr: ["err\n"], status: 3)
        connection.execHandler.set { _ in stream }
        let collected = Locked(Data())
        let status = try await session.run("make 'all'") { chunk in
            collected.update { $0.append(chunk) }
        }
        #expect(status == 3)
        let text = String(decoding: collected.get(), as: UTF8.self)
        #expect(text == "out\nerr\n" || text == "err\nout\n")
        #expect(stream.input == RemoteCommandScript.plain("make 'all'"))
        #expect(stream.input.contains("-c 'make '\\''all'\\''' </dev/null"))
        #expect(stream.inputClosed.get())
        #expect(connection.streams.get().map(\.command) == [RemoteCommandScript.execLine])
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
        let command = Task { try await session.run("true") { _ in } }
        defer { stream.release() }
        try #require(await eventually { connection.streams.get().count == 1 })

        session.close()

        #expect(await eventually { stream.cancelled.get() })
        #expect(terminal.state == .connected)
        await #expect(throws: CancellationError.self) { _ = try await command.value }
        engine.close(terminal)
    }

    @Test func closingStopsTheRemoteProcessGroupBeforeLeavingTheConnection() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        let connection = try #require(transport.last)
        let stream = FakeExecStream(hold: true)
        connection.execHandler.set { _ in stream }
        let openDuringStop = Locked(false)
        connection.beforeExec.set { openDuringStop.set(!connection.closed.get()) }
        let command = Task { try await session.run("find / -delete") { _ in } }
        try #require(await eventually { connection.streams.get().count == 1 })
        try await Task.sleep(for: .milliseconds(30))

        session.close()

        await #expect(throws: CancellationError.self) { _ = try await command.value }
        let stops = connection.execs.get().filter { $0.command == RemoteCommandScript.execLine }
        #expect(stops.count == 1)
        #expect(stops.first?.stdin.hasPrefix("t=-\(FakeExecStream.pid)\n") == true)
        #expect(stops.first?.stdin.contains("kill -TERM $t") == true)
        #expect(openDuringStop.get())
        #expect(await eventually { connection.closed.get() })
    }

    @Test func unconfirmedStopIsReportedAsSuch() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        let connection = try #require(transport.last)
        connection.scriptStatus.set(1)
        let stream = FakeExecStream(hold: true)
        connection.execHandler.set { _ in stream }
        let command = Task { try await session.run("sleep 600") { _ in } }
        try #require(await eventually { connection.streams.get().count == 1 })
        try await Task.sleep(for: .milliseconds(30))

        command.cancel()

        await #expect(throws: CommandFailure.stopUnconfirmed) { _ = try await command.value }
        session.close()
    }

    @Test func processReportIsNotPartOfTheOutput() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        transport.last?.execHandler.set { _ in FakeExecStream(stderr: ["warning\n"]) }
        let collected = Locked<[CommandOutputStream: String]>([:])
        _ = try await session.run("make", sudoPassword: nil) { stream, chunk in
            collected.update { $0[stream, default: ""] += String(decoding: chunk, as: UTF8.self) }
        }
        #expect(collected.get() == [.stderr: "warning\n"])
        session.close()
    }

    @Test func processReportIsFoundAfterLoginShellOutput() {
        var parser = RemoteMarkerParser()
        let first = parser.feed(Data("bashrc: hello\n\u{1}termos-pg".utf8))
        #expect(first.output.isEmpty)
        #expect(first.decided == nil)
        let second = parser.feed(Data("id 77 1\nwarning\n".utf8))
        #expect(second.output == Data("bashrc: hello\nwarning\n".utf8))
        #expect(second.decided == .some(RemoteProcess(pid: 77, leadsGroup: true)))
        #expect(parser.feed(Data("later\n".utf8)).output == Data("later\n".utf8))
    }

    @Test func stderrWithoutAReportMeansTheWrapperDidNotStart() {
        var parser = RemoteMarkerParser()
        #expect(parser.feed(Data("sh: not found\n".utf8)).decided == nil)
        #expect(parser.end() == Data("sh: not found\n".utf8))
        var flooded = RemoteMarkerParser()
        let result = flooded.feed(Data(repeating: 0x61, count: RemoteMarkerParser.limit + 1))
        #expect(result.decided == .some(nil))
        #expect(result.output.count == RemoteMarkerParser.limit + 1)
    }

    @Test func aStopWithoutAProcessReportIsUnconfirmed() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        let connection = try #require(transport.last)
        connection.execHandler.set { _ in FakeExecStream(hold: true, startsShell: false) }
        let command = Task { try await session.run("sleep 600") { _ in } }
        try #require(await eventually { connection.streams.get().count == 1 })

        command.cancel()

        await #expect(throws: CommandFailure.stopUnconfirmed) { _ = try await command.value }
        #expect(connection.execs.get().map(\.command) == [PlatformProbe.posixCommand])
        session.close()
    }

    @Test func sudoPasswordFollowsTheShellReportAndNeverTheCommand() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        let started = FakeExecStream()
        transport.last?.execHandler.set { _ in started }
        _ = try await session.run("systemctl restart nginx", sudoPassword: "hunter2") { _, _ in }
        let script = RemoteCommandScript.primed("systemctl restart nginx")
        #expect(started.input == script + "hunter2\n")
        #expect(!script.contains("hunter2"))
        #expect(script.contains("eval 'systemctl restart nginx' </dev/null"))

        let missing = FakeExecStream(status: 127, startsShell: false)
        transport.last?.execHandler.set { _ in missing }
        await #expect(throws: CommandFailure.shellUnavailable) {
            _ = try await session.run("true", sudoPassword: "hunter2") { _, _ in }
        }
        #expect(!missing.input.contains("hunter2"))
        session.close()
    }

    /// The login shell only sees `RemoteCommandScript.execLine`, so a csh-family login shell
    /// cannot leave the password on the command's stdin.
    @Test(arguments: ["/bin/tcsh", "/bin/csh", "/bin/zsh", "/bin/bash", "/bin/sh"])
    func passwordNeverReachesTheCommandUnderAnyLoginShell(_ shell: String) async throws {
        try #require(FileManager.default.isExecutableFile(atPath: shell))
        try await withDeadline(.seconds(30), "Commands under \(shell)") { try await runUnderLoginShell(shell) }
    }

    private func runUnderLoginShell(_ shell: String) async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        transport.last?.rawExecHandler.set { command in try LocalExecStream(shell: shell, command: command) }

        func run(_ command: String, validate: String) async throws -> (Int32, String) {
            let text = Locked("")
            let status = try await session.run(command, sudoPassword: "s3cret pw'x", validate: validate) { _, chunk in
                text.update { $0 += String(decoding: chunk, as: UTF8.self) }
            }
            return (status, text.get())
        }

        // Validation that does not read its input, as sudo with a cached timestamp.
        let (status, output) = try await run("cat; echo end", validate: "true")
        #expect(status == 0)
        #expect(output == "end\n")
        // The password reaches validation exactly.
        let (checked, _) = try await run("true", validate: #"{ IFS= read -r x; [ "$x" = "s3cret pw'x" ]; }"#)
        #expect(checked == 0)
        // Failed validation runs nothing.
        let (refused, nothing) = try await run("echo ran", validate: "false")
        #expect(refused != 0)
        #expect(!nothing.contains("ran"))
        session.close()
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
            _ = try await session.run("true") { _ in }
        }
    }

    @Test("Cancelling a running command ends it on the server")
    func cancelRun() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        let stream = FakeExecStream(hold: true)
        transport.last?.execHandler.set { _ in stream }
        let run = Task { try await session.run("sleep 100") { _ in } }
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

/// A local process standing in for a remote command, started by `shell -c command` as sshd
/// starts commands with the login shell.
final class LocalExecStream: SSHExecStream, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let ended = Locked<(status: Int32?, waiters: [CheckedContinuation<Int32, Never>])>((nil, []))

    init(shell: String, command: String) throws {
        signal(SIGPIPE, SIG_IGN)
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-c", command]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": shell, "HOME": NSTemporaryDirectory()]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let ended = ended
        process.terminationHandler = { process in
            let status = process.terminationStatus
            let waiters = ended.update { state in
                state.status = status
                defer { state.waiters = [] }
                return state.waiters
            }
            for waiter in waiters { waiter.resume(returning: status) }
        }
        try process.run()
    }

    func readStdout() async throws -> Data? { await Self.read(output) }
    func readStderr() async throws -> Data? { await Self.read(errors) }

    /// Blocks a dispatch thread, not a cooperative one: the pump needs a cooperative thread to
    /// write the input that these reads wait for.
    private static func read(_ pipe: Pipe) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let data = pipe.fileHandleForReading.availableData
                continuation.resume(returning: data.isEmpty ? nil : data)
            }
        }
    }

    func write(_ data: Data) async throws { try input.fileHandleForWriting.write(contentsOf: data) }
    func closeInput() async { try? input.fileHandleForWriting.close() }

    /// Waits for the termination handler. Process.waitUntilExit on a cooperative thread was seen
    /// to sleep forever after the shell had exited and been reaped (macOS 26).
    func exitStatus() async throws -> Int32 {
        await withCheckedContinuation { continuation in
            let status: Int32? = ended.update { state in
                if state.status == nil { state.waiters.append(continuation) }
                return state.status
            }
            if let status { continuation.resume(returning: status) }
        }
    }

    func cancel() async { process.terminate() }
}
