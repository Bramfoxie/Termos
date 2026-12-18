import Foundation
import TermosSSH
import TermosStore
import Testing
@testable import TermosSession

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    @discardableResult
    func update<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

/// What one connect call does.
enum ConnectScript: Sendable {
    case succeed
    case fail(SSHError)
    /// Asks the prompt handler first. Host key prompts fail the connect unless accepted;
    /// a password prompt succeeds only with `expected`.
    case prompt(SSHPrompt, expected: String?)
    /// Asks each prompt in order, as `prompt` does, stopping at the first failure.
    case prompts([SSHPrompt], expected: String?)
}

final class FakeShell: SSHShell, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var ended = false
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var written = Locked<Data>(Data())
    let reads = Locked(0)
    let sizes = Locked<[(Int, Int)]>([])
    let exitCode = Locked<Int32?>(nil)
    let closed = Locked(false)
    let cancelledReads = Locked(0)
    let failWrites = Locked(false)
    /// What waitForEnd reports; the exit status as a bare status when nil.
    let end = Locked<SSHShellEnd?>(nil)
    /// Makes waitForEnd never return, as an ssh process that does not exit.
    let hangsOnEnd = Locked(false)

    func push(_ text: String) { push(Data(text.utf8)) }

    func push(_ data: Data) {
        let waiter = lock.withLock {
            chunks.append(data)
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }

    /// Ends output, as the remote shell exiting with `status`. `end` is what the transport
    /// reports about how the shell ended.
    func exit(_ status: Int32, end: SSHShellEnd? = nil) {
        exitCode.set(status)
        self.end.set(end)
        let waiter = lock.withLock {
            ended = true
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }

    func read() async throws -> Data? {
        while true {
            try Task.checkCancellation()
            enum Step { case data(Data), end, wait }
            let step: Step = lock.withLock {
                if !chunks.isEmpty {
                    reads.update { $0 += 1 }
                    return .data(chunks.removeFirst())
                }
                return ended ? .end : .wait
            }
            switch step {
            case .data(let data): return data
            case .end: return nil
            case .wait:
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let now = lock.withLock {
                            if !chunks.isEmpty || ended || Task.isCancelled { return true }
                            waiter = continuation
                            return false
                        }
                        if now { continuation.resume() }
                    }
                } onCancel: {
                    cancelledReads.update { $0 += 1 }
                    let waiter = lock.withLock {
                        defer { self.waiter = nil }
                        return self.waiter
                    }
                    waiter?.resume()
                }
            }
        }
    }

    func write(_ data: Data) async throws {
        guard !closed.get(), !failWrites.get() else { throw SSHError.unknown(text: "Shell closed") }
        written.update { $0.append(data) }
    }

    func resize(cols: Int, rows: Int) async throws {
        sizes.update { $0.append((cols, rows)) }
    }

    func close() async {
        closed.set(true)
        if exitCode.get() == nil { exit(255) }
    }

    func waitForEnd() async -> SSHShellEnd {
        while hangsOnEnd.get() {
            if Task.isCancelled { return .status(-1) }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let status = await waitForExit()
        return end.get() ?? .status(status)
    }

    func waitForExit() async -> Int32 {
        while exitCode.get() == nil {
            if Task.isCancelled { return -1 }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return exitCode.get() ?? -1
    }

    var writtenText: String { String(decoding: written.get(), as: UTF8.self) }
}

final class FakeConnection: SSHConnection, @unchecked Sendable {
    let state: AsyncStream<SSHConnectionState>
    private let continuation: AsyncStream<SSHConnectionState>.Continuation
    let shells = Locked<[FakeShell]>([])
    let forwards = Locked<[SSHPortForward]>([])
    let cancelled = Locked<[SSHPortForward]>([])
    let closed = Locked(false)
    let alive = Locked(true)
    /// Makes close() wait until the test ends, as a connection stuck in teardown.
    let hangsOnClose = Locked(false)
    /// Ports that fail with localPortInUse.
    let busyPorts: Set<Int>
    let endpoint: SSHEndpoint
    /// The SFTP server behind the sftp subsystem; nil refuses the subsystem.
    let sftp: FakeSFTPServer?
    let subsystems = Locked<[FakeSFTPSession]>([])
    /// Answers execStream: output and exit status per command.
    let execHandler = Locked<@Sendable (String) -> FakeExecStream>({ _ in FakeExecStream() })
    let streams = Locked<[(command: String, stream: FakeExecStream)]>([])
    /// Answers execStream with a stream of any kind in place of execHandler, unrecorded.
    let rawExecHandler = Locked<(@Sendable (String) throws -> any SSHExecStream)?>(nil)
    /// Commands run through exec, with their input.
    let execs = Locked<[(command: String, stdin: String)]>([])
    /// Exit status of a /bin/sh script run through exec, as the stop of a command.
    let scriptStatus = Locked<Int32>(0)
    /// Output of the Windows platform probe. When set, the host behaves as Windows: `sh` is
    /// missing and the probe answers with this text.
    let windowsProbe = Locked<String?>(nil)
    /// Awaited by exec before it answers, as a slow liveness probe.
    let beforeExec = Locked<(@Sendable () async -> Void)?>(nil)
    /// Awaited by addForward after the forward is registered, as a slow transport reply.
    let afterAddForward = Locked<(@Sendable () async -> Void)?>(nil)
    /// Awaited by cancelForward before the listener is gone.
    let beforeCancelForward = Locked<(@Sendable () async -> Void)?>(nil)

    init(endpoint: SSHEndpoint, busyPorts: Set<Int>, sftp: FakeSFTPServer? = nil) {
        self.endpoint = endpoint
        self.busyPorts = busyPorts
        self.sftp = sftp
        (state, continuation) = AsyncStream.makeStream(of: SSHConnectionState.self)
        continuation.yield(.connecting)
        continuation.yield(.connected)
    }

    /// Drops the transport, as when the server goes away.
    func lose() {
        alive.set(false)
        continuation.yield(.disconnected(.lost(.connectionLost)))
        continuation.finish()
        for shell in shells.get() { shell.exit(255) }
        for session in subsystems.get() { session.drop() }
    }

    func exec(_ command: String, stdin: Data?, timeout: TimeInterval?) async throws -> ExecResult {
        if let hook = beforeExec.get() { await hook() }
        guard alive.get() else { throw SSHError.connectionLost }
        execs.update { $0.append((command, String(decoding: stdin ?? Data(), as: UTF8.self))) }
        if command == RemoteCommandScript.execLine {
            return ExecResult(stdout: Data(), stderr: Data(), exitStatus: scriptStatus.get())
        }
        let windows = windowsProbe.get()
        if command == PlatformProbe.posixCommand {
            if windows != nil {
                return ExecResult(stdout: Data(), stderr: Data("'sh' is not recognized\r\n".utf8), exitStatus: 1)
            }
            return ExecResult(stdout: Data("termos-posix Linux\nFake OS 1.0\n".utf8), stderr: Data(), exitStatus: 0)
        }
        if command == PlatformProbe.windowsCommand {
            return ExecResult(stdout: Data((windows ?? "").utf8), stderr: Data(), exitStatus: windows == nil ? 127 : 0)
        }
        if command.hasPrefix("powershell ") {
            return ExecResult(stdout: Data(), stderr: Data(), exitStatus: scriptStatus.get())
        }
        return ExecResult(stdout: Data(), stderr: Data(), exitStatus: 0)
    }

    func execStream(_ command: String) async throws -> any SSHExecStream {
        guard alive.get() else { throw SSHError.connectionLost }
        if let raw = rawExecHandler.get() { return try raw(command) }
        let stream = execHandler.get()(command)
        if command == RemoteCommandScript.execLine || command == WindowsCommandScript.execLine, stream.startsShell {
            stream.report.set(Data("\u{1}termos-pgid \(FakeExecStream.pid) 1\n".utf8))
        }
        streams.update { $0.append((command, stream)) }
        return stream
    }

    func openSubsystem(_ name: String) async throws -> any SSHSubsystemChannel {
        guard alive.get() else { throw SSHError.connectionLost }
        guard name == "sftp", let sftp else { throw SSHError.sessionFailed }
        let session = sftp.session()
        subsystems.update { $0.append(session) }
        return session
    }

    func openShell(term: String, cols: Int, rows: Int) async throws -> any SSHShell {
        guard alive.get() else { throw SSHError.connectionLost }
        let shell = FakeShell()
        shells.update { $0.append(shell) }
        return shell
    }

    func addForward(_ forward: SSHPortForward) async throws -> SSHActiveForward {
        guard alive.get() else { throw SSHError.connectionLost }
        if busyPorts.contains(forward.port) { throw SSHError.forwardFailed(.localPortInUse) }
        forwards.update { $0.append(forward) }
        if let hook = afterAddForward.get() { await hook() }
        return SSHActiveForward(forward: forward, port: forward.port == 0 ? 40123 : forward.port)
    }

    func cancelForward(_ forward: SSHPortForward) async throws {
        if let hook = beforeCancelForward.get() { await hook() }
        cancelled.update { $0.append(forward) }
    }

    func activeForwards() async -> [SSHActiveForward] { [] }

    func close() async {
        while hangsOnClose.get() {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard !closed.get() else { return }
        closed.set(true)
        alive.set(false)
        continuation.yield(.disconnected(.closed))
        continuation.finish()
        for shell in shells.get() where shell.exitCode.get() == nil { shell.exit(255) }
    }
}

/// A remote command with scripted output. `hold` keeps it running until `release()`. Run as a
/// supervised command, it first reports `pid` on stderr unless `startsShell` is false, as a host
/// without /bin/sh.
final class FakeExecStream: SSHExecStream, @unchecked Sendable {
    static let pid = 4242
    let startsShell: Bool
    let report = Locked<Data?>(nil)
    private let stdout: Locked<[Data]>
    private let stderr: Locked<[Data]>
    let status: Int32
    let stdin = Locked(Data())
    let inputClosed = Locked(false)
    let cancelled = Locked(false)
    private let held: Locked<Bool>
    private let waiters = Locked<[CheckedContinuation<Void, Never>]>([])

    init(stdout: [String] = [], stderr: [String] = [], status: Int32 = 0, hold: Bool = false, startsShell: Bool = true) {
        self.startsShell = startsShell
        self.stdout = Locked(stdout.map { Data($0.utf8) })
        self.stderr = Locked(stderr.map { Data($0.utf8) })
        self.status = status
        held = Locked(hold)
    }

    /// Output given as raw bytes, such as text in a Windows code page.
    init(stdoutBytes: [Data], stderrBytes: [Data] = [], status: Int32 = 0) {
        startsShell = true
        stdout = Locked(stdoutBytes)
        stderr = Locked(stderrBytes)
        self.status = status
        held = Locked(false)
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
        return stdout.update { $0.isEmpty ? nil : $0.removeFirst() }
    }

    /// The script a supervised command sent, with any input after it.
    var input: String { String(decoding: stdin.get(), as: UTF8.self) }

    func readStderr() async throws -> Data? {
        if let report = report.update({ value in defer { value = nil }; return value }) { return report }
        try await waitWhileHeld()
        return stderr.update { $0.isEmpty ? nil : $0.removeFirst() }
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

final class FakeTransport: SSHTransport, @unchecked Sendable {
    let scripts = Locked<[ConnectScript]>([])
    let connections = Locked<[FakeConnection]>([])
    let connectCount = Locked(0)
    let credentialsSeen = Locked<[[SSHCredential]]>([])
    let busyPorts: Set<Int>
    /// Holds connects until released, to test joining an attempt in flight.
    let gate = Locked<CheckedContinuation<Void, Never>?>(nil)
    let holdConnects = Locked(false)
    /// The SFTP server every new connection offers.
    let sftp = Locked<FakeSFTPServer?>(nil)
    /// The Windows probe output every new connection answers with; nil for a POSIX host.
    let windowsProbe = Locked<String?>(nil)

    init(busyPorts: Set<Int> = []) {
        self.busyPorts = busyPorts
    }

    func enqueue(_ script: ConnectScript...) { scripts.update { $0.append(contentsOf: script) } }

    var last: FakeConnection? { connections.get().last }

    func releaseHeldConnect() {
        holdConnects.set(false)
        gate.update { continuation in
            continuation?.resume()
            continuation = nil
        }
    }

    func connect(
        to endpoint: SSHEndpoint, credentials: [SSHCredential], jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler
    ) async throws -> any SSHConnection {
        connectCount.update { $0 += 1 }
        credentialsSeen.update { $0.append(credentials) }
        if holdConnects.get() {
            await withCheckedContinuation { continuation in gate.set(continuation) }
        }
        let script = scripts.update { $0.isEmpty ? ConnectScript.succeed : $0.removeFirst() }
        switch script {
        case .succeed:
            break
        case .fail(let error):
            throw error
        case .prompt(let prompt, let expected):
            try await ask(prompt, expected: expected, endpoint: endpoint, promptHandler: promptHandler)
        case .prompts(let prompts, let expected):
            for prompt in prompts {
                try await ask(prompt, expected: expected, endpoint: endpoint, promptHandler: promptHandler)
            }
        }
        let connection = FakeConnection(endpoint: endpoint, busyPorts: busyPorts, sftp: sftp.get())
        connection.windowsProbe.set(windowsProbe.get())
        connections.update { $0.append(connection) }
        return connection
    }
}

extension FakeTransport {
    fileprivate func ask(_ prompt: SSHPrompt, expected: String?, endpoint: SSHEndpoint, promptHandler: SSHPromptHandler) async throws {
        let response = await promptHandler(prompt)
        try Task.checkCancellation()
        switch prompt {
        case .hostKeyUnknown:
            guard case .accept = response else { throw SSHError.hostKeyRejected(endpoint: endpoint) }
        case .hostKeyChanged:
            guard case .accept = response else { throw SSHError.hostKeyChanged(endpoint: endpoint) }
        default:
            guard case .value(let value) = response, value == expected else {
                throw SSHError.authenticationFailed(endpoint: endpoint)
            }
        }
    }
}

struct FakeResolver: RouteResolving {
    var routes: [ConnectTarget: ConnectionRoute]

    init(_ routes: [ConnectTarget: ConnectionRoute]) { self.routes = routes }

    func route(for target: ConnectTarget) async throws -> ConnectionRoute {
        guard let route = routes[target] else { throw SessionFailure.hostNotFound }
        return route
    }

    func credentials(for hop: RouteHop) async throws -> [SSHCredential] { [.none] }
}

/// A resolver whose routes a test can change, as a host edit does.
final class MutableResolver: RouteResolving, @unchecked Sendable {
    let routes: Locked<[ConnectTarget: ConnectionRoute]>
    /// Awaited before a route is returned, as a slow store.
    let beforeRoute = Locked<(@Sendable () async -> Void)?>(nil)

    init(_ routes: [ConnectTarget: ConnectionRoute]) { self.routes = Locked(routes) }

    func route(for target: ConnectTarget) async throws -> ConnectionRoute {
        if let hook = beforeRoute.get() { await hook() }
        guard let route = routes.get()[target] else { throw SessionFailure.hostNotFound }
        return route
    }

    func credentials(for hop: RouteHop) async throws -> [SSHCredential] { [.none] }
}

final class FakeSaver: SecretSaving, @unchecked Sendable {
    let saved = Locked<[(TypedSecret, UUID)]>([])
    func save(_ secret: TypedSecret, identity: UUID) async throws {
        saved.update { $0.append((secret, identity)) }
    }
}

/// Sleeps return at once and are recorded, so reconnect loops run without real waits.
final class TestClock: EngineClock, @unchecked Sendable {
    let sleeps = Locked<[Duration]>([])
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let offset = Locked<TimeInterval>(0)
    var now: Date { start.addingTimeInterval(offset.get()) }
    func sleep(for duration: Duration) async throws {
        sleeps.update { $0.append(duration) }
        try Task.checkCancellation()
        await Task.yield()
    }
    func random() -> Double { 0 }
    func advance(_ seconds: TimeInterval) { offset.update { $0 += seconds } }
}

@MainActor
final class FakeEvents: SystemEventSource {
    var handler: (@MainActor (SystemEvent) -> Void)?
    func start(_ handler: @escaping @MainActor (SystemEvent) -> Void) { self.handler = handler }
    func stop() { handler = nil }
    func send(_ event: SystemEvent) { handler?(event) }
}

enum Fixture {
    static let hostID = UUID()
    static let otherHostID = UUID()
    static let identityID = UUID()

    static let hop = RouteHop(
        name: "api-eu-1", endpoint: SSHEndpoint(host: "10.0.4.12", port: 22, username: "deploy"),
        hostID: hostID, identityID: identityID, identityKind: .password)
    static let route = ConnectionRoute(hops: [hop])

    static func resolver() -> FakeResolver {
        FakeResolver([.host(hostID): route])
    }

    static func forward(
        id: UUID = UUID(), kind: ForwardKind = .local, rules: [ForwardRule]? = nil, enabled: Bool = true,
        autoStart: AutoStartPolicy = .followGlobal
    ) -> ForwardSnapshot {
        ForwardSnapshot(
            id: id, name: "Postgres", kind: kind,
            rules: rules ?? [ForwardRule(bindAddress: "127.0.0.1", listenPort: 15432, destinationHost: "db", destinationPort: 5432)],
            hostID: hostID, hostLabel: "api-eu-1", folderID: nil, folderName: nil, enabled: enabled,
            autoStart: autoStart, tint: nil, sortIndex: 0, createdAt: Date(), lastConnectedAt: nil)
    }
}

/// Polls `condition` on the main actor until it holds or `timeout` passes.
@MainActor
func eventually(timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// Runs `body` and records an issue when it has not finished after `limit`. The test then
/// returns and leaves `body` running, so a stall fails the test instead of hanging the run:
/// a time limit trait cannot end a test that waits on something that ignores cancellation.
@MainActor
func withDeadline(
    _ limit: Duration, _ what: String, sourceLocation: SourceLocation = #_sourceLocation,
    _ body: @escaping @MainActor @Sendable () async throws -> Void
) async throws {
    let work = Task { @MainActor in try await body() }
    let finished = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let settled = Locked(false)
        let settle: @Sendable (Bool) -> Void = { finished in
            if settled.update({ done in defer { done = true }; return !done }) {
                continuation.resume(returning: finished)
            }
        }
        Task { _ = await work.result; settle(true) }
        Task { try? await Task.sleep(for: limit); settle(false) }
    }
    guard finished else {
        work.cancel()
        Issue.record("\(what) did not finish within \(limit)", sourceLocation: sourceLocation)
        return
    }
    try await work.value
}
