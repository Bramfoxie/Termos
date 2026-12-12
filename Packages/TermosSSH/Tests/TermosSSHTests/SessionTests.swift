@testable import TermosSSH
import Foundation
import Testing

@Suite("Exec and shell", .serialized)
struct SessionTests {
    enum ShellOutcome: Sendable {
        case chunk(Data)
        case eof
        case timeout
    }

    /// Timeout-bounded single read. A timeout cancels the underlying read
    /// and clears the in-flight flag via read's defer, so the shell stays usable.
    static func readSoon(_ shell: any SSHShell, timeout: TimeInterval) async -> ShellOutcome {
        await withTaskGroup(of: ShellOutcome.self) { group in
            group.addTask {
                do {
                    guard let data = try await shell.read() else { return .eof }
                    return .chunk(data)
                } catch is CancellationError {
                    return .timeout
                } catch {
                    return .eof
                }
            }
            group.addTask {
                _ = try? await Task.sleep(for: .seconds(timeout))
                return .timeout
            }
            guard let first = await group.next() else { return .timeout }
            group.cancelAll()
            return first
        }
    }

    /// Reads until `predicate` matches the accumulated transcript or `timeout` expires.
    /// Returns the transcript; the caller checks the predicate for the failure message.
    static func readUntil(
        _ shell: any SSHShell, timeout: TimeInterval,
        predicate: (String) -> Bool, transcript: inout Data
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(String(data: transcript, encoding: .utf8) ?? "") {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return }
            switch await readSoon(shell, timeout: min(remaining, 5)) {
            case .chunk(let data):
                transcript.append(data)
            case .eof:
                return
            case .timeout:
                return
            }
        }
    }

    /// Drains output until the shell goes quiet for `quiet` seconds (or
    /// `timeout` expires). Interactive shells can drop input typed while
    /// they are still redrawing, so tests settle before each write.
    static func drainQuiet(
        _ shell: any SSHShell, quiet: TimeInterval = 1.5, timeout: TimeInterval = 20,
        transcript: inout Data
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        var quietUntil = Date().addingTimeInterval(quiet)
        while Date() < quietUntil, Date() < deadline {
            let remaining = min(quietUntil.timeIntervalSinceNow, deadline.timeIntervalSinceNow)
            guard remaining > 0 else { break }
            switch await readSoon(shell, timeout: min(remaining, 5)) {
            case .chunk(let data):
                transcript.append(data)
                quietUntil = Date().addingTimeInterval(quiet)
            case .eof:
                return
            case .timeout:
                return
            }
        }
    }

    /// Bounded wait for shell exit. Uses an unstructured task plus polling
    /// because a task group would join a wedged waiter forever.
    static func waitForExitBounded(_ shell: any SSHShell, timeout: TimeInterval = 20) async -> Int32? {        let holder = LockedBox<Int32?>(nil)
        let task: Task<Void, Never> = Task {
            let code = await shell.waitForExit()
            holder.set(code)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while holder.get() == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let code = holder.get() else {
            task.cancel()
            return nil
        }
        return code
    }
    @Test("Exec splits stdout, stderr and exit status")
    func execSplit() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let result = try await connection.exec(
            "sh -c 'echo on-out; echo on-err >&2; exit 41'", stdin: nil)
        #expect(result.stdoutText == "on-out\n")
        #expect(result.stderrText.contains("on-err"))
        #expect(result.exitStatus == 41)
        await connection.close()
    }

    @Test("Exec pipes stdin")
    func execStdin() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let input = Data("sticky-bytes-123".utf8)
        let result = try await connection.exec("cat", stdin: input)
        #expect(result.stdout == input)
        #expect(result.exitStatus == 0)
        await connection.close()
    }

    @Test("Shell echoes and resizes")
    func shellEchoResize() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let shell = try await connection.openShell(term: "xterm-256color", cols: 80, rows: 24)
        var transcript = Data()
        func text() -> String {
            String(data: transcript, encoding: .utf8) ?? ""
        }
        await Self.drainQuiet(shell, transcript: &transcript)
        try await shell.write(Data("stty size\n".utf8))
        await Self.readUntil(shell, timeout: 15, predicate: { $0.contains("24 80") }, transcript: &transcript)
        #expect(text().contains("24 80"), "initial size, got: \(text().suffix(200))")
        await Self.drainQuiet(shell, transcript: &transcript)
        try await shell.write(Data("echo shell-ok-1\n".utf8))
        await Self.readUntil(shell, timeout: 15, predicate: { $0.contains("shell-ok-1") }, transcript: &transcript)
        #expect(text().contains("shell-ok-1"))
        try await shell.resize(cols: 120, rows: 40)
        await Self.drainQuiet(shell, transcript: &transcript)
        try await shell.write(Data("stty size\n".utf8))
        await Self.readUntil(shell, timeout: 15, predicate: { $0.contains("40 120") }, transcript: &transcript)
        #expect(text().contains("40 120"), "resized size, got: \(text().suffix(200))")
        await Self.drainQuiet(shell, transcript: &transcript)
        try await shell.write(Data("exit\n".utf8))
        var exitTranscript = Data()
        await Self.readUntil(shell, timeout: 20, predicate: { _ in false }, transcript: &exitTranscript)
        guard let code = await Self.waitForExitBounded(shell) else {
            Issue.record(
                "shell did not exit; output: \(String(data: exitTranscript, encoding: .utf8)?.suffix(200) ?? "")")
            await connection.close()
            return
        }
        #expect(code == 0)
        await connection.close()
    }

    @Test("Slow reader receives every byte")
    func slowReader() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let shell = try await connection.openShell(term: "xterm-256color", cols: 80, rows: 24)
        var settle = Data()
        await Self.drainQuiet(shell, transcript: &settle)
        // Flood output while keeping the typed line short: a huge input
        // line can stall interactive line editors, which is not what this
        // test measures. head closes the pipeline so the shell prompt returns.
        try await shell.write(Data("yes 0123456789abcdef | head -c 200000; echo; echo END\n".utf8))
        var received = Data()
        var chunks = 0
        let deadline = Date().addingTimeInterval(60)
        readLoop: while Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            switch await Self.readSoon(shell, timeout: min(remaining, 10)) {
            case .chunk(let chunk):
                chunks += 1
                #expect(chunk.count <= 32768)
                received.append(chunk)
                // PTY output translates LF to CRLF.
                if (String(data: received, encoding: .utf8) ?? "").contains("END\r\n") {
                    break readLoop
                }
                // Read deliberately slowly so output piles up behind us.
                try await Task.sleep(for: .milliseconds(5))
            case .eof:
                break readLoop
            case .timeout:
                break readLoop
            }
        }
        let text = String(data: received, encoding: .utf8) ?? ""
        #expect(text.contains("END\r\n"), "got \(received.count)B in \(chunks) chunks: \(text.suffix(200).debugDescription)")
        #expect(chunks > 1)
        #expect(text.count > 100000)
        try await shell.write(Data("exit\n".utf8))
        // Keep draining so the slave's TTY restore can complete; an
        // undrained PTY can wedge the slave in tcsetattr at exit.
        let exitDeadline = Date().addingTimeInterval(25)
        drainExit: while Date() < exitDeadline {
            let remaining = exitDeadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            switch await Self.readSoon(shell, timeout: min(remaining, 5)) {
            case .chunk(let chunk):
                received.append(chunk)
            case .eof:
                break drainExit
            case .timeout:
                break drainExit
            }
        }
        _ = await Self.waitForExitBounded(shell)
        await connection.close()
    }

    @Test("Concurrent reads are rejected")
    func concurrentReadRejected() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let shell = try await connection.openShell(term: "xterm-256color", cols: 80, rows: 24)
        // Settle so the pinned read below blocks instead of racing startup output.
        var settle = Data()
        await Self.drainQuiet(shell, transcript: &settle)
        try await Task.sleep(for: .milliseconds(200))
        let first = Task { try await shell.read() }
        try await Task.sleep(for: .milliseconds(300))
        var rejected = false
        do {
            _ = try await shell.read()
        } catch {
            rejected = true
        }
        #expect(rejected)
        await shell.close()
        _ = try? await first.value
        await connection.close()
    }

    @Test("Closed shell reads nil and new shell works")
    func descriptorReuse() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let first = try await connection.openShell(term: "xterm-256color", cols: 80, rows: 24)
        var firstSettle = Data()
        await Self.drainQuiet(first, transcript: &firstSettle)
        try await first.write(Data("echo one\n".utf8))
        let firstOutcome = await Self.readSoon(first, timeout: 15)
        guard case .chunk = firstOutcome else {
            Issue.record("no output from first shell: \(firstOutcome)")
            await first.close()
            await connection.close()
            return
        }
        await first.close()
        #expect(try await first.read() == nil)
        let second = try await connection.openShell(term: "xterm-256color", cols: 80, rows: 24)
        var secondSettle = Data()
        await Self.drainQuiet(second, transcript: &secondSettle)
        try await second.write(Data("echo two\n".utf8))
        var secondTranscript = Data()
        await Self.readUntil(
            second, timeout: 15, predicate: { $0.contains("two") },
            transcript: &secondTranscript)
        #expect((String(data: secondTranscript, encoding: .utf8) ?? "").contains("two"))
        await second.close()
        await connection.close()
    }

    @Test("Final output survives shell exit")
    func finalOutput() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let shell = try await connection.openShell(term: "xterm-256color", cols: 80, rows: 24)
        var settle = Data()
        await Self.drainQuiet(shell, transcript: &settle)
        try await shell.write(Data("echo final-marker-7; exit\n".utf8))
        var transcript = Data()
        let deadline = Date().addingTimeInterval(20)
        readLoop: while Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            switch await Self.readSoon(shell, timeout: min(remaining, 5)) {
            case .chunk(let chunk):
                transcript.append(chunk)
            case .eof:
                break readLoop
            case .timeout:
                break readLoop
            }
        }
        #expect((String(data: transcript, encoding: .utf8) ?? "").contains("final-marker-7"))
        #expect(await shell.waitForExit() == 0)
        await connection.close()
    }

    @Test("Closing the connection forbids new shells")
    func closeForbidsShells() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        await connection.close()
        do {
            _ = try await connection.openShell(term: "xterm-256color", cols: 80, rows: 24)
            Issue.record("shell opened after close")
        } catch {
        }
        do {
            _ = try await connection.exec("echo hi", stdin: nil)
            Issue.record("exec ran after close")
        } catch let error as SSHError {
            #expect(error == .connectionLost)
        }
    }

    @Test("Close unblocks a pending shell read")
    func closeUnblocksReader() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let shell = try await connection.openShell(term: "xterm-256color", cols: 80, rows: 24)
        var settle = Data()
        await Self.drainQuiet(shell, transcript: &settle)
        let reader = Task { try await shell.read() }
        try await Task.sleep(for: .milliseconds(300))
        await connection.close()
        let outcome = try await reader.value
        #expect(outcome == nil)
    }

    @Test("Exec output past the limit fails instead of growing")
    func execOutputLimit() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: context.stateDirectory,
                askpassPath: context.askpass,
                execOutputLimit: 4096))
        let connection = try await transport.connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        do {
            _ = try await connection.exec("head -c 100000 /dev/zero", stdin: nil)
            Issue.record("over-limit exec must fail")
        } catch let error as SSHError {
            guard case .unknown(let text) = error else {
                Issue.record("wrong error: \(error)")
                await connection.close()
                return
            }
            #expect(text.contains("output limit"))
        }
        await connection.close()
    }

    @Test("Exec timeout surfaces timedOut")
    func execTimeout() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        do {
            _ = try await connection.exec("sleep 5", stdin: nil, timeout: 1)
            Issue.record("timed-out exec must fail")
        } catch let error as SSHError {
            #expect(error == .timedOut(endpoint: context.endpoint))
        }
        await connection.close()
    }

    @Test("Cancelling exec reports cancelled")
    func execCancellation() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let task = Task {
            try await connection.exec("sleep 30", stdin: nil)
        }
        try await Task.sleep(for: .seconds(1))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("cancelled exec must throw")
        } catch let error as SSHError {
            #expect(error == .cancelled)
        }
        await connection.close()
    }

    @Test("Exec carries multi-megabyte stdin")
    func execLargeStdin() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let input = Data((0..<(5 * 1024 * 1024)).map { UInt8($0 & 0xFF) })
        let result = try await connection.exec("cat", stdin: input)
        #expect(result.stdout == input)
        #expect(result.exitStatus == 0)
        await connection.close()
    }

    @Test("Killing the master during exec reports loss")
    func killDuringExec() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let task = Task {
            try await connection.exec("sleep 30", stdin: nil)
        }
        let deadline = Date().addingTimeInterval(10)
        var pid: Int32?
        while pid == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            if let native = connection as? OpenSSHConnection {
                pid = native.master?.pid
            }
        }
        guard let pid else {
            Issue.record("master never appeared")
            task.cancel()
            _ = await task.result
            await connection.close()
            return
        }
        Darwin.kill(pid, SIGKILL)
        do {
            _ = try await task.value
            Issue.record("exec past master death must throw")
        } catch let error as SSHError {
            #expect(error == .connectionLost)
        }
        await connection.close()
    }

    @Test("A remote exit 255 is not mistaken for transport loss")
    func remoteExit255() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let result = try await connection.exec("sh -c 'exit 255'", stdin: nil)
        #expect(result.exitStatus == 255)
        // The connection must still be usable afterwards.
        let again = try await connection.exec("echo alive", stdin: nil)
        #expect(again.stdoutText == "alive\n")
        await connection.close()
    }

    @Test("Wrong password falls back to the key")
    func passwordFallbackToKey() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [
                .password("wrong-password"),
                .privateKey(pem: context.keys.ed25519PEM, passphrase: nil),
            ],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let result = try await connection.exec("echo fallback-ok", stdin: nil)
        #expect(result.stdoutText == "fallback-ok\n")
        await connection.close()
    }

    @Test("Exec through one jump host")
    func jumpHost() async throws {
        let askpass = try skipIfMissingAskpass()
        let keys = try SharedKeys.shared.get()
        let hop = try TestServer(authorizedKeys: [keys.ed25519Pub])
        try hop.start()
        defer { hop.stop() }
        let target = try TestServer(authorizedKeys: [keys.protectedPub])
        try target.start()
        defer { target.stop() }
        let username = ProcessInfo.processInfo.userName
        let stateDirectory = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: stateDirectory) }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: stateDirectory, askpassPath: askpass))
        let seen = LockedArray<SSHPrompt>()
        let connection = try await transport.connect(
            to: SSHEndpoint(host: "127.0.0.1", port: target.port, username: username),
            credentials: [.privateKey(pem: keys.protectedPEM, passphrase: keys.passphrase)],
            jumpHosts: [
                SSHJumpHost(
                    endpoint: SSHEndpoint(host: "127.0.0.1", port: hop.port, username: username),
                    credentials: [.privateKey(pem: keys.ed25519PEM, passphrase: nil)])
            ],
            promptHandler: { prompt in
                seen.append(prompt)
                if case .hostKeyUnknown = prompt { return .accept }
                if case .hostKeyChanged = prompt { return .accept }
                return .decline
            })
        let result = try await connection.exec("echo jump-ok", stdin: nil)
        #expect(result.stdoutText == "jump-ok\n")
        let hops = seen.all.compactMap { prompt -> Int? in
            switch prompt {
            case .hostKeyUnknown(let endpoint, _, _): return endpoint.port
            case .hostKeyChanged(let endpoint, _, _, _): return endpoint.port
            default: return nil
            }
        }
        #expect(hops.contains(hop.port))
        #expect(hops.contains(target.port))
        await connection.close()
    }

    @Test("Cancellation leaves no socket, key file or agent")
    func cancellationCleanup() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let transport = makeTransport(context)
        let release = LockedBox<CheckedContinuation<SSHPromptResponse, Never>?>()
        let finished = LockedBox<Bool>(false)
        let task = Task {
            defer { finished.set(true) }
            _ = try await transport.connect(
                to: context.endpoint,
                credentials: [.none],
                jumpHosts: [],
                promptHandler: { _ in
                    await withCheckedContinuation { continuation in
                        release.set(continuation)
                    }
                })
        }
        let deadline = Date().addingTimeInterval(60)
        while release.get() == nil, !finished.get(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard release.get() != nil else {
            Issue.record("host key prompt never arrived before the task ended")
            task.cancel()
            _ = await task.result
            return
        }
        task.cancel()
        if let continuation = release.get() {
            continuation.resume(returning: .decline)
        }
        do {
            _ = try await task.value
            Issue.record("cancelled connect must throw")
        } catch let error as SSHError {
            #expect(error == .cancelled)
        }
        var gone = false
        for _ in 0..<50 where !gone {
            try await Task.sleep(for: .milliseconds(100))
            gone = (try? await TestSupport.processesReferencing(context.stateDirectory))?.isEmpty
                ?? false
        }
        #expect(gone)
        _ = await task.result
    }

    @Test("Killed master surfaces connection loss")
    func masterKilled() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        guard let native = connection as? OpenSSHConnection,
            let pid = native.master?.pid
        else {
            Issue.record("connection is not an OpenSSHConnection")
            return
        }
        Darwin.kill(pid, SIGKILL)
        let end = await waitForDisconnected(connection)
        #expect(end == .disconnected(.lost(.connectionLost)))
        await connection.close()
    }

    @Test("System agent authenticates")
    func systemAgent() async throws {
        let askpass = try skipIfMissingAskpass()
        let keys = try SharedKeys.shared.get()
        let server = try TestServer(authorizedKeys: [keys.ed25519Pub])
        try server.start()
        defer { server.stop() }
        let agentDirectory = try TestSupport.makeDirectory(named: "agent")
        defer { try? FileManager.default.removeItem(atPath: agentDirectory) }
        let agent = AgentManager(
            socketPath: "\(agentDirectory)/agent.sock",
            agentPath: "/usr/bin/ssh-agent",
            addPath: "/usr/bin/ssh-add")
        let base = SSHCommandBuilder.baseEnvironment(home: agentDirectory, sshDirectory: "/usr/bin")
        try await agent.start(environment: base)
        defer { agent.stop() }
        try await agent.addKey(pem: Data(keys.ed25519PEM.utf8), environment: base)
        let stateDirectory = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: stateDirectory) }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: stateDirectory,
                askpassPath: askpass,
                systemAgentSocket: agent.socketPath))
        let connection = try await transport.connect(
            to: SSHEndpoint(
                host: "127.0.0.1", port: server.port,
                username: ProcessInfo.processInfo.userName),
            credentials: [.agent],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let result = try await connection.exec("echo agent-ok", stdin: nil)
        #expect(result.stdoutText == "agent-ok\n")
        await connection.close()
    }

    @Test("Missing system agent fails authentication")
    func systemAgentMissing() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: context.stateDirectory,
                askpassPath: context.askpass,
                systemAgentSocket: "\(context.stateDirectory)/no-agent.sock"))
        do {
            _ = try await transport.connect(
                to: context.endpoint,
                credentials: [.agent],
                jumpHosts: [],
                promptHandler: acceptHostKeys())
            Issue.record("missing agent socket must fail")
        } catch let error as SSHError {
            #expect(error == .authenticationFailed(endpoint: context.endpoint))
        }
    }
}

final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func set(_ value: Value) {
        lock.withLock { self.value = value }
    }

    func get() -> Value {
        lock.withLock { value }
    }
}

extension LockedBox where Value == CheckedContinuation<SSHPromptResponse, Never>? {
    convenience init() {
        self.init(nil)
    }
}
