import Foundation
import TermosSSH
import TermosSession

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    @discardableResult
    func update<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

/// An SSH transport that behaves as OpenSSH does at the boundary that matters for agents:
/// it checks the server key against the trusted one first, asks about an unknown or changed
/// key, and only then delivers the credentials, which it records.
final class FakeAITransport: SSHTransport, @unchecked Sendable {
    struct Delivery: Sendable {
        var endpoint: SSHEndpoint
        var passwords: [String]
    }

    /// The key each server offers, by "host:port". A missing entry offers "key-1".
    let serverKeys = Locked<[String: String]>([:])
    /// The keys the user trusts, by "host:port".
    let trusted = Locked<[String: String]>([:])
    let deliveries = Locked<[Delivery]>([])
    let prompts = Locked<[String]>([])
    let connections = Locked<[FakeAIConnection]>([])
    let sftp = FakeSFTPServer()
    /// Answers each remote command.
    let execHandler = Locked<@Sendable (String) -> FakeExecStream>({ _ in FakeExecStream() })
    /// Local ports whose forwards fail as in use.
    let busyPorts = Locked<Set<Int>>([])
    /// Output of the Windows platform probe. When set, new connections behave as a Windows host.
    let windowsProbe = Locked<String?>(nil)

    static func key(_ endpoint: SSHEndpoint) -> String { "\(endpoint.host):\(endpoint.port)" }

    func trust(_ host: String, port: Int = 22, key: String = "key-1") {
        trusted.update { $0["\(host):\(port)"] = key }
    }

    func offer(_ host: String, port: Int = 22, key: String) {
        serverKeys.update { $0["\(host):\(port)"] = key }
    }

    var deliveredPasswords: [String] { deliveries.get().flatMap(\.passwords) }

    func connect(
        to endpoint: SSHEndpoint, credentials: [SSHCredential], jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler
    ) async throws -> any SSHConnection {
        let name = Self.key(endpoint)
        let offered = serverKeys.get()[name] ?? "key-1"
        switch trusted.get()[name] {
        case offered?:
            break
        case nil:
            prompts.update { $0.append("unknown") }
            let answer = await promptHandler(.hostKeyUnknown(endpoint: endpoint, keyType: "ssh-ed25519", fingerprint: "SHA256:" + offered))
            try Task.checkCancellation()
            guard case .accept = answer else { throw SSHError.hostKeyRejected(endpoint: endpoint) }
            trusted.update { $0[name] = offered }
        case let old?:
            prompts.update { $0.append("changed") }
            let answer = await promptHandler(.hostKeyChanged(
                endpoint: endpoint, keyType: "ssh-ed25519", oldFingerprint: "SHA256:" + old, newFingerprint: "SHA256:" + offered))
            try Task.checkCancellation()
            guard case .accept = answer else { throw SSHError.hostKeyChanged(endpoint: endpoint) }
            trusted.update { $0[name] = offered }
        }
        let passwords = credentials.compactMap { credential -> String? in
            if case .password(let value) = credential { return value }
            return nil
        }
        deliveries.update { $0.append(Delivery(endpoint: endpoint, passwords: passwords)) }
        let connection = FakeAIConnection(endpoint: endpoint, sftp: sftp, execHandler: execHandler, busyPorts: busyPorts)
        connection.windowsProbe.set(windowsProbe.get())
        connections.update { $0.append(connection) }
        return connection
    }
}

final class FakeAIConnection: SSHConnection, @unchecked Sendable {
    let state: AsyncStream<SSHConnectionState>
    private let continuation: AsyncStream<SSHConnectionState>.Continuation
    let endpoint: SSHEndpoint
    let sftp: FakeSFTPServer
    let execHandler: Locked<@Sendable (String) -> FakeExecStream>
    let streams = Locked<[(command: String, stream: FakeExecStream)]>([])
    /// Scripts run through exec, as the stop of a command.
    let scripts = Locked<[String]>([])
    /// Exit status of those scripts; nonzero leaves a stop unconfirmed.
    let scriptStatus = Locked<Int32>(0)
    let windowsProbe = Locked<String?>(nil)
    let forwards = Locked<[SSHPortForward]>([])
    let alive = Locked(true)
    let busyPorts: Locked<Set<Int>>

    init(
        endpoint: SSHEndpoint, sftp: FakeSFTPServer, execHandler: Locked<@Sendable (String) -> FakeExecStream>,
        busyPorts: Locked<Set<Int>> = Locked([])
    ) {
        self.endpoint = endpoint
        self.sftp = sftp
        self.execHandler = execHandler
        self.busyPorts = busyPorts
        (state, continuation) = AsyncStream.makeStream(of: SSHConnectionState.self)
        continuation.yield(.connecting)
        continuation.yield(.connected)
    }

    func exec(_ command: String, stdin: Data?, timeout: TimeInterval?) async throws -> ExecResult {
        guard alive.get() else { throw SSHError.connectionLost }
        let windows = windowsProbe.get()
        if command == "sh -s" {
            if windows != nil { return ExecResult(stdout: Data(), stderr: Data("'sh' is not recognized".utf8), exitStatus: 1) }
            return ExecResult(stdout: Data("termos-posix Linux\nTest Linux 1\n".utf8), stderr: Data(), exitStatus: 0)
        }
        if let script = Self.powershellScript(command) {
            if script.contains("'termos-windows'") {
                return ExecResult(stdout: Data((windows ?? "").utf8), stderr: Data(), exitStatus: windows == nil ? 127 : 0)
            }
            scripts.update { $0.append(script) }
            return ExecResult(stdout: Data(), stderr: Data(), exitStatus: scriptStatus.get())
        }
        guard command == RemoteCommandScript.execLine else { return ExecResult(stdout: Data(), stderr: Data(), exitStatus: 0) }
        scripts.update { $0.append(String(decoding: stdin ?? Data(), as: UTF8.self)) }
        return ExecResult(stdout: Data(), stderr: Data(), exitStatus: scriptStatus.get())
    }

    /// The script of a `powershell -EncodedCommand` command line.
    static func powershellScript(_ command: String) -> String? {
        guard command.hasPrefix("powershell "), let encoded = command.split(separator: " ").last,
              let bytes = Data(base64Encoded: String(encoded)) else { return nil }
        return String(data: bytes, encoding: .utf16LittleEndian)
    }

    func execStream(_ command: String) async throws -> any SSHExecStream {
        guard alive.get() else { throw SSHError.connectionLost }
        let stream = execHandler.get()(command)
        if command == RemoteCommandScript.execLine || command == WindowsCommandScript.execLine {
            stream.report.set(Data("\u{1}termos-pgid 4242 1\n".utf8))
        }
        streams.update { $0.append((command, stream)) }
        return stream
    }

    func openSubsystem(_ name: String) async throws -> any SSHSubsystemChannel {
        guard alive.get() else { throw SSHError.connectionLost }
        guard name == "sftp" else { throw SSHError.sessionFailed }
        return sftp.session()
    }

    func openShell(term: String, cols: Int, rows: Int) async throws -> any SSHShell {
        throw SSHError.sessionFailed
    }

    func addForward(_ forward: SSHPortForward) async throws -> SSHActiveForward {
        guard alive.get() else { throw SSHError.connectionLost }
        if busyPorts.get().contains(forward.port) { throw SSHError.forwardFailed(.localPortInUse) }
        forwards.update { $0.append(forward) }
        return SSHActiveForward(forward: forward, port: forward.port == 0 ? 40123 : forward.port)
    }

    func cancelForward(_ forward: SSHPortForward) async throws {}

    func activeForwards() async -> [SSHActiveForward] { [] }

    func close() async {
        guard alive.get() else { return }
        alive.set(false)
        continuation.yield(.disconnected(.closed))
        continuation.finish()
    }

    /// The network drops the connection.
    func drop() {
        guard alive.get() else { return }
        alive.set(false)
        continuation.yield(.disconnected(.lost(.connectionLost)))
        continuation.finish()
    }
}

/// A remote command with scripted output. `hold` keeps it running until `release()`.
final class FakeExecStream: SSHExecStream, @unchecked Sendable {
    private let stdout: Locked<[Data]>
    private let stderr: Locked<[Data]>
    let status: Int32
    let stdin = Locked(Data())
    /// The first stderr line, read before any hold, as the process report of the command wrapper.
    let report = Locked<Data?>(nil)
    let inputClosed = Locked(false)
    let cancelled = Locked(false)
    private let held: Locked<Bool>
    private let waiters = Locked<[CheckedContinuation<Void, Never>]>([])
    /// When set, chunks are read in this order across both streams: true marks stdout.
    private let order: Locked<[Bool]>?

    init(stdout: [Data], stderr: [Data] = [], status: Int32 = 0, hold: Bool = false) {
        self.stdout = Locked(stdout)
        self.stderr = Locked(stderr)
        self.status = status
        held = Locked(hold)
        order = nil
    }

    /// Output whose stdout and stderr chunks are read in exactly the given order.
    init(sequence: [(stdout: Bool, text: String)], status: Int32 = 0) {
        stdout = Locked(sequence.filter(\.stdout).map { Data($0.text.utf8) })
        stderr = Locked(sequence.filter { !$0.stdout }.map { Data($0.text.utf8) })
        self.status = status
        held = Locked(false)
        order = Locked(sequence.map(\.stdout))
    }

    private func waitForTurn(stdout isStdout: Bool) async {
        guard let order else { return }
        while let next = order.get().first, next != isStdout, !cancelled.get() {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    private func take(_ chunks: Locked<[Data]>) -> Data? {
        let chunk = chunks.update { $0.isEmpty ? nil : $0.removeFirst() }
        if chunk != nil { order?.update { _ = $0.isEmpty ? nil : $0.removeFirst() } }
        return chunk
    }

    convenience init(stdout: [String] = [], stderr: [String] = [], status: Int32 = 0, hold: Bool = false) {
        self.init(stdout: stdout.map { Data($0.utf8) }, stderr: stderr.map { Data($0.utf8) }, status: status, hold: hold)
    }

    func release() {
        held.set(false)
        let pending = waiters.update { list in defer { list = [] }; return list }
        pending.forEach { $0.resume() }
    }

    private func waitWhileHeld() async throws {
        if held.get() {
            await withCheckedContinuation { continuation in
                if held.get() { waiters.update { $0.append(continuation) } } else { continuation.resume() }
            }
        }
        if cancelled.get() { throw SSHError.cancelled }
    }

    func readStdout() async throws -> Data? {
        try await waitWhileHeld()
        await waitForTurn(stdout: true)
        return take(stdout)
    }

    /// The wrapper script with any input written after it.
    var input: String { String(decoding: stdin.get(), as: UTF8.self) }

    func readStderr() async throws -> Data? {
        if let report = report.update({ value in defer { value = nil }; return value }) { return report }
        try await waitWhileHeld()
        await waitForTurn(stdout: false)
        return take(stderr)
    }

    func write(_ data: Data) async throws { stdin.update { $0.append(data) } }
    func closeInput() async { inputClosed.set(true) }

    func exitStatus() async throws -> Int32 {
        try await waitWhileHeld()
        return status
    }

    func cancel() async {
        cancelled.set(true)
        release()
    }
}
