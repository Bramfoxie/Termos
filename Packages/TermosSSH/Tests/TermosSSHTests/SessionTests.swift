@testable import TermosSSH
import Foundation
import Testing

@Suite("Exec and shell", .serialized)
struct SessionTests {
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
        let output = LockedArray<Data>()
        let reader = Task {
            for await chunk in shell.output {
                output.append(chunk)
            }
        }
        func text() -> String {
            String(data: output.all.reduce(Data(), +), encoding: .utf8) ?? ""
        }
        await shell.write(Data("stty size\n".utf8))
        var sized = false
        for _ in 0..<150 where !sized {
            try await Task.sleep(for: .milliseconds(100))
            sized = text().contains("24 80")
        }
        if !sized {
            Issue.record("no initial size, captured: \(text().suffix(500))")
        }
        await shell.write(Data("echo shell-ok-1\n".utf8))
        var found = false
        for _ in 0..<150 where !found {
            try await Task.sleep(for: .milliseconds(100))
            found = text().contains("shell-ok-1")
        }
        if !found {
            Issue.record("no echo, captured: \(text().prefix(500))")
        }
        await shell.resize(cols: 120, rows: 40)
        await shell.write(Data("stty size\n".utf8))
        found = false
        for _ in 0..<150 where !found {
            try await Task.sleep(for: .milliseconds(100))
            found = text().contains("40 120")
        }
        if !found {
            Issue.record("no resized size, captured: \(text().suffix(500))")
        }
        await shell.write(Data("exit\n".utf8))
        let code = await shell.waitForExit()
        if code != 0 {
            Issue.record("shell exited with \(code), captured: \(text().suffix(500))")
        }
        await reader.value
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
                if case .hostKeyUnknown = prompt { return .value("yes") }
                if case .hostKeyChanged = prompt { return .value("yes") }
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
        try agent.start(environment: base)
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
