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

    static func readSoon(_ shell: any SSHShell, timeout: TimeInterval) async -> ShellOutcome {
        switch await within(timeout, { try await shell.read() }) {
        case .none: return .timeout
        case .some(.success(.none)): return .eof
        case .some(.success(.some(let chunk))): return .chunk(chunk)
        case .some(.failure(let error)) where error is CancellationError: return .timeout
        case .some(.failure(let error)):
            Issue.record(error)
            return .eof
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

    /// Waits until the shell runs commands by echoing a computed marker,
    /// retyping it in case a starting shell discarded early input.
    static func waitUntilReady(
        _ shell: any SSHShell, timeout: TimeInterval = 20, transcript: inout Data
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        let nonce = UInt32.random(in: 0...UInt32.max)
        var attempt = 0
        while Date() < deadline {
            attempt += 1
            let expected = "ready-\(nonce)-\(attempt)-42"
            try await shell.write(Data("echo ready-\(nonce)-\(attempt)-$((40+2))\n".utf8))
            await readUntil(
                shell, timeout: min(2, max(0.1, deadline.timeIntervalSinceNow)),
                predicate: { $0.contains(expected) }, transcript: &transcript)
            if String(decoding: transcript, as: UTF8.self).contains(expected) { return }
        }
        Issue.record("shell never became ready: \(String(decoding: transcript.suffix(200), as: UTF8.self))")
        throw SSHError.timedOut(endpoint: SSHEndpoint(host: "shell", username: "test"))
    }

    /// Runs body and returns its value, or nil once seconds have passed.
    /// The deadline holds even when body never resumes.
    static func within<Value: Sendable>(
        _ seconds: TimeInterval, _ body: @escaping @Sendable () async throws -> Value
    ) async -> Result<Value, any Error>? {
        let holder = LockedBox<Result<Value, any Error>?>(nil)
        let task = Task { holder.set(await Result { try await body() }) }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while holder.get() == nil, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard let result = holder.get() else {
            task.cancel()
            return nil
        }
        return result
    }

    /// Bounded wait for shell exit. Uses an unstructured task plus polling
    /// because a task group would join a wedged waiter forever.
    static func waitForExitBounded(_ shell: any SSHShell, timeout: TimeInterval = 20) async -> Int32? {
        let holder = LockedBox<Int32?>(nil)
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
        try await Self.waitUntilReady(shell, transcript: &transcript)
        try await shell.write(Data("stty size\n".utf8))
        await Self.readUntil(shell, timeout: 15, predicate: { $0.contains("24 80") }, transcript: &transcript)
        #expect(text().contains("24 80"), "initial size, got: \(text().suffix(200))")
        try await Self.waitUntilReady(shell, transcript: &transcript)
        try await shell.write(Data("echo shell-ok-$((3-2))\n".utf8))
        await Self.readUntil(shell, timeout: 15, predicate: { $0.contains("shell-ok-1") }, transcript: &transcript)
        #expect(text().contains("shell-ok-1"))
        try await shell.resize(cols: 120, rows: 40)
        try await Self.waitUntilReady(shell, transcript: &transcript)
        try await shell.write(Data("stty size\n".utf8))
        await Self.readUntil(shell, timeout: 15, predicate: { $0.contains("40 120") }, transcript: &transcript)
        #expect(text().contains("40 120"), "resized size, got: \(text().suffix(200))")
        try await Self.waitUntilReady(shell, transcript: &transcript)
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
        try await Self.waitUntilReady(shell, transcript: &settle)
        try await shell.write(Data("head -c 200000 /dev/zero | tr '\\000' X; echo; echo E\"\"ND\n".utf8))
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
        #expect(text.contains(String(repeating: "X", count: 200000) + "\r\nEND\r\n"))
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
        let shell = try OpenSSHShell(argv: ["/bin/sleep","15"], environment: [:], cols: 80, rows: 24)
        let first = Task { try await shell.read() }
        let deadline = ContinuousClock.now + .seconds(2)
        while !shell.hasPendingRead && ContinuousClock.now < deadline { await Task.yield() }
        try #require(shell.hasPendingRead)
        await #expect(throws: SSHError.unknown(text: "shell: concurrent read")) {
            try await shell.read()
        }
        await shell.close()
        let outcome = try #require(await Self.within(5) { try await first.value })
        #expect(try outcome.get() == nil)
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
        try await Self.waitUntilReady(first, transcript: &firstSettle)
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
        try await Self.waitUntilReady(second, transcript: &secondSettle)
        try await second.write(Data("echo t\"wo\"\n".utf8))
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
        try await Self.waitUntilReady(shell, transcript: &settle)
        try await shell.write(Data("echo final-marker-$((3+4)); exit\n".utf8))
        var transcript = Data()
        var reachedEOF = false
        let deadline = Date().addingTimeInterval(20)
        readLoop: while Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            switch await Self.readSoon(shell, timeout: min(remaining, 5)) {
            case .chunk(let chunk):
                transcript.append(chunk)
            case .eof:
                reachedEOF = true
                break readLoop
            case .timeout:
                break readLoop
            }
        }
        #expect((String(data: transcript, encoding: .utf8) ?? "").contains("final-marker-7"))
        #expect(reachedEOF)
        #expect(await Self.waitForExitBounded(shell) == 0)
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
        try await Self.waitUntilReady(shell, transcript: &settle)
        // The shell then prints nothing more, so the next read stays pending.
        try await shell.write(Data("stty -echo; printf 'silent-%s|' $((6*7)); exec sh -c 'while kill -0 $PPID 2>/dev/null; do sleep 0.2; done'\n".utf8))
        await Self.readUntil(
            shell, timeout: 10, predicate: { $0.contains("silent-42|") }, transcript: &settle)
        try #require(String(decoding: settle, as: UTF8.self).contains("silent-42|"))
        let reader = Task { try await shell.read() }
        let native = try #require(shell as? OpenSSHShell)
        let end = ContinuousClock.now + .seconds(3)
        while !native.hasPendingRead && ContinuousClock.now < end { await Task.yield() }
        try #require(native.hasPendingRead)
        await connection.close()
        let outcome = try #require(await Self.within(5) { try await reader.value })
        #expect(try outcome.get() == nil)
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
        await #expect(throws: SSHError.unknown(text: "Process exceeded output limit")) {
            try await connection.exec("head -c 3000 /dev/zero; head -c 3000 /dev/zero >&2", stdin: nil)
        }
        #expect(try await connection.exec("head -c 2000 /dev/zero; head -c 2000 /dev/zero >&2", stdin: nil)
            .stderr.count == 2000)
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
        let marker = context.stateDirectory + "/cancel"
        let task = Task {
            try await connection.exec("touch " + SSHRemoteCommand.quote(marker) + " && sleep 3", stdin: nil)
        }
        let end = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: marker), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: marker))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("cancelled exec must throw")
        } catch let error as SSHError {
            #expect(error == .cancelled)
        }
        await connection.close()
    }

    @Test("Execs past the concurrency cap queue and cancelled waiters leave")
    func execConcurrencyCap() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: context.stateDirectory,
                askpassPath: context.askpass,
                maxConcurrentExecs: 1,
                maxQueuedExecs: 2))
        let connection = try await transport.connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let root = context.stateDirectory + "/"
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root + name) }
        @Sendable func touch(_ name: String) -> String { "touch " + SSHRemoteCommand.quote(root + name) }
        let holder = Task {
            try await connection.exec(
                touch("held") + "; while [ ! -e " + SSHRemoteCommand.quote(root + "release")
                    + " ]; do sleep 0.05; done", stdin: nil)
        }
        let end = ContinuousClock.now + .seconds(5)
        while !exists("held"), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(exists("held"))
        let cancelled = Task { try await connection.exec(touch("cancelled"), stdin: nil) }
        let queued = Task { try await connection.exec(touch("queued"), stdin: nil) }
        let native = try #require(connection as? OpenSSHConnection)
        let queuedBy = ContinuousClock.now + .seconds(5)
        while native.execGate.waitingCount != 2, ContinuousClock.now < queuedBy {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(native.execGate.waitingCount == 2)
        await #expect(throws: SSHError.execQueueFull) {
            try await connection.exec(touch("overflow"), stdin: nil)
        }
        #expect(!exists("queued"))
        cancelled.cancel()
        let start = ContinuousClock.now
        await #expect(throws: SSHError.cancelled) { try await cancelled.value }
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(!exists("queued"))
        let expired = try #require(await Self.within(3) {
            try await connection.exec(touch("expired"), stdin: nil, timeout: 0.1)
        })
        #expect(throws: SSHError.timedOut(endpoint: context.endpoint)) { try expired.get() }
        #expect(!exists("expired"))
        FileManager.default.createFile(atPath: root + "release", contents: nil)
        #expect(try await holder.value.exitStatus == 0)
        #expect(try await queued.value.exitStatus == 0)
        #expect(exists("queued"))
        #expect(!exists("cancelled"))
        #expect(!exists("overflow"))
        #expect(!exists("expired"))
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
        let marker = context.stateDirectory + "/started"
        let task = Task {
            // The loop ends with the server session, so no remote process outlives the test.
            try await connection.exec(
                "touch " + SSHRemoteCommand.quote(marker)
                    + "; parent=$PPID; while kill -0 $parent 2>/dev/null; do sleep 0.2; done", stdin: nil)
        }
        let deadline = Date().addingTimeInterval(10)
        var pid: Int32?
        while pid == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            if FileManager.default.fileExists(atPath: marker), let native = connection as? OpenSSHConnection {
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

    @Test("A session refused by the server leaves the connection up")
    func refusedSessionKeepsConnection() async throws {
        let askpass = try skipIfMissingAskpass()
        let keys = try SharedKeys.shared.get()
        let server = try TestServer(authorizedKeys: [keys.ed25519Pub], extraOptions: ["MaxSessions 1"])
        try server.start()
        defer { server.stop() }
        let state = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let connection = try await OpenSSHTransport(
            configuration: OpenSSHConfiguration(stateDirectory: state, askpassPath: askpass)
        ).connect(
            to: SSHEndpoint(host: "127.0.0.1", port: server.port, username: ProcessInfo.processInfo.userName),
            credentials: [.privateKey(pem: keys.ed25519PEM, passphrase: nil)], jumpHosts: [],
            promptHandler: acceptHostKeys())
        let marker = state + "/busy"
        let busy = Task {
            try await connection.exec("touch " + SSHRemoteCommand.quote(marker) + "; sleep 2", stdin: nil)
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: marker), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await #expect(throws: SSHError.sessionFailed) { try await connection.exec("true", stdin: nil) }
        #expect(try await busy.value.exitStatus == 0)
        #expect(try await connection.exec("echo alive", stdin: nil).stdoutText == "alive\n")
        await connection.close()
        #expect(await waitForDisconnected(connection) == .disconnected(.closed))
    }

    @Test("A stopped master is slow, not lost")
    func stoppedMasterIsNotLoss() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [], promptHandler: acceptHostKeys())
        let native = try #require(connection as? OpenSSHConnection)
        let pid = try #require(native.master?.pid)
        try #require(kill(pid, SIGSTOP) == 0)
        await #expect(throws: SSHError.timedOut(endpoint: context.endpoint)) {
            try await connection.exec("true", stdin: nil, timeout: 1)
        }
        try await Task.sleep(for: .seconds(1.5))
        kill(pid, SIGCONT)
        #expect(try await connection.exec("echo resumed", stdin: nil).stdoutText == "resumed\n")
        await connection.close()
        #expect(await waitForDisconnected(connection) == .disconnected(.closed))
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
        let stateDirectory = try TestSupport.makeDirectory(prefix: "%")
        defer { try? FileManager.default.removeItem(atPath: stateDirectory) }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: stateDirectory, askpassPath: askpass))
        let seen = LockedArray<SSHPrompt>()
        let progress = LockedArray<SSHConnectionState>()
        let jumpEndpoint = SSHEndpoint(host: "127.0.0.1", port: hop.port, username: username)
        let targetEndpoint = SSHEndpoint(host: "127.0.0.1", port: target.port, username: username)
        let connection = try await transport.connect(
            to: targetEndpoint,
            credentials: [.privateKey(pem: keys.protectedPEM, passphrase: keys.passphrase)],
            jumpHosts: [
                SSHJumpHost(
                    endpoint: SSHEndpoint(host: "127.0.0.1", port: hop.port, username: username),
                    credentials: [.privateKey(pem: keys.ecdsaPEM, passphrase: nil), .privateKey(pem: keys.ed25519PEM, passphrase: nil)])
            ],
            promptHandler: { prompt in
                seen.append(prompt)
                if case .hostKeyUnknown = prompt { return .accept }
                if case .hostKeyChanged = prompt { return .accept }
                return .decline
            }, onProgress: { progress.append($0) })
        #expect(progress.all == [
            .connecting, .authenticating,
            .authenticatingHop(SSHHopProgress(index: 0, count: 2, endpoint: jumpEndpoint)),
            .authenticatingHop(SSHHopProgress(index: 1, count: 2, endpoint: targetEndpoint)), .connected,
        ])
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
        let context = try makeContext(authenticationMethods: "publickey,password")
        defer { context.cleanup() }
        let transport = makeTransport(context)
        let release = LockedBox<CheckedContinuation<SSHPromptResponse, Never>?>()
        let finished = LockedBox<Bool>(false)
        let task = Task {
            defer { finished.set(true) }
            _ = try await transport.connect(
                to: context.endpoint,
                credentials: [.privateKeyWithAdditionalAuthentication(
                    pem: context.keys.ed25519PEM, passphrase: nil, authentication: .password(nil))],
                jumpHosts: [],
                promptHandler: { prompt in
                    if case .hostKeyUnknown = prompt { return .accept }
                    guard case .passwordAttempt(let endpoint, _, _) = prompt, endpoint == context.endpoint else {
                        return .decline
                    }
                    return await withCheckedContinuation { continuation in
                        release.set(continuation)
                    }
                })
        }
        let deadline = Date().addingTimeInterval(10)
        while release.get() == nil, !finished.get(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard release.get() != nil else {
            Issue.record("Password prompt never arrived after public-key authentication")
            task.cancel()
            _ = await task.result
            return
        }
        defer {
            task.cancel()
            release.get()?.resume(returning: .decline)
        }
        let runtime = try #require(FileManager.default.contentsOfDirectory(atPath: context.stateDirectory)
            .first { $0.hasPrefix("c-") })
        let directory = context.stateDirectory + "/" + runtime
        let socket = try #require(FileManager.default.contentsOfDirectory(atPath: directory)
            .first { $0.hasPrefix("g-") })
        let keys = try await ProcessRunner.run(
            path: "/usr/bin/ssh-add", arguments: ["-l"],
            environment: ["SSH_AUTH_SOCK": directory + "/" + socket], timeout: 3)
        let listed = try await ProcessRunner.run(
            path: "/usr/bin/ssh-keygen", arguments: ["-l", "-f", "-"],
            stdin: Data(context.keys.ed25519Pub.utf8), timeout: 5)
        let expected = try #require(
            String(decoding: listed.stdout, as: UTF8.self).split(separator: " ").dropFirst().first)
        #expect(keys.exitCode == 0)
        #expect(String(decoding: keys.stdout, as: UTF8.self).contains(expected))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("cancelled connect must throw")
        } catch let error as SSHError {
            #expect(error == .cancelled)
        }
        #expect(try await TestSupport.processesReferencing(context.stateDirectory).isEmpty)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: context.stateDirectory)
        #expect(remaining.allSatisfy { $0 == "kh.lock" || $0 == "kh" })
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
        let lease = try RuntimeLease(directory: agentDirectory + "/runtime")
        let socket = agentDirectory + "/agent.sock"
        let base = SSHCommandBuilder.baseEnvironment(home: agentDirectory, sshDirectory: "/usr/bin")
        let agent = try await SupervisedChild.launch(helper: askpass,
            argv: ["/usr/bin/ssh-agent", "-D", "-a", socket, "-t", "300"], environment: base, lease: lease)
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: socket), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        var environment = base
        environment["SSH_AUTH_SOCK"] = socket
        let added = try await ProcessRunner.run(path: "/usr/bin/ssh-add", arguments: ["-q", "-"],
            environment: environment, stdin: Data(keys.ed25519PEM.utf8))
        #expect(added.exitCode == 0)

        let stateDirectory = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: stateDirectory) }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: stateDirectory,
                askpassPath: askpass,
                systemAgentSocket: socket))
        let connection = try await transport.connect(
            to: SSHEndpoint(
                host: "127.0.0.1", port: server.port,
                username: ProcessInfo.processInfo.userName),
            credentials: [.agent],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let result = try await connection.exec("echo agent-ok", stdin: nil)
        await agent.stop()
        #expect(result.stdoutText == "agent-ok\n")
        await connection.close()
    }

    @Test("Missing system agent is a local failure")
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
            #expect(error == .agentUnavailable)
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
