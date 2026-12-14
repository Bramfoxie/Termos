import Foundation
import Observation
import TermosSFTP
import TermosSSH

public enum CommandSessionState: Sendable, Equatable {
    case idle
    case connecting(ConnectProgress)
    case waitingForUser(SessionPrompt)
    case connected
    /// Closed by its owner.
    case closed
    case failed(SessionFailure)

    public var isOpen: Bool {
        switch self {
        case .idle, .connecting, .waitingForUser, .connected: true
        case .closed, .failed: false
        }
    }
}

public enum CommandOutputStream: Sendable, Hashable {
    case stdout
    case stderr
}

/// How a command session treats the questions of its connection attempt.
public struct CommandPromptRules: Sendable, Equatable {
    /// A changed host key ends the attempt at once instead of waiting for an answer.
    public var rejectsChangedHostKey: Bool

    public init(rejectsChangedHostKey: Bool = true) {
        self.rejectsChangedHostKey = rejectsChangedHostKey
    }
}

/// Remote commands and SFTP without a terminal, on the pooled connection of a target.
///
/// Prompts of the attempt are shown in `state` for the user to answer through `answer(_:)`;
/// the session never answers one itself. A lost connection fails the session for good: the
/// owner opens a new one to reconnect.
@MainActor
@Observable
public final class CommandSession: Identifiable {
    public nonisolated let id: UUID
    public let target: ConnectTarget
    public let rules: CommandPromptRules
    public private(set) var state: CommandSessionState = .idle
    public private(set) var route: ConnectionRoute?
    /// Called once when the session leaves the connected state without `close()`.
    @ObservationIgnored public var onLost: ((CommandSession) -> Void)?

    @ObservationIgnored private let context: SessionContext
    @ObservationIgnored private let user = UUID()
    @ObservationIgnored private var key: RouteKey?
    @ObservationIgnored private var connection: (any SSHConnection)?
    @ObservationIgnored private var attempt: Task<any SSHConnection, any Error>?
    @ObservationIgnored private var refusedKey: SSHEndpoint?
    @ObservationIgnored private var commands: [UUID: Task<Int32, any Error>] = [:]
    @ObservationIgnored private let admits: (@MainActor (ConnectionRoute) async -> Bool)?

    init(
        id: UUID, target: ConnectTarget, rules: CommandPromptRules, context: SessionContext,
        admits: (@MainActor (ConnectionRoute) async -> Bool)? = nil
    ) {
        self.id = id
        self.target = target
        self.rules = rules
        self.context = context
        self.admits = admits
    }

    /// Connects, waiting while a prompt is shown. Cancelling the caller gives up the attempt.
    public func connect() async throws(SessionFailure) {
        guard state == .idle else {
            if state == .connected { return }
            throw .ssh(.connectionLost)
        }
        let route: ConnectionRoute
        do {
            route = try await context.resolver.route(for: target)
        } catch {
            state = .failed(sessionFailure(error))
            throw sessionFailure(error)
        }
        guard state == .idle else { throw .ssh(.cancelled) }
        if let admits {
            let admitted = await admits(route)
            guard state == .idle else { throw .ssh(.cancelled) }
            guard admitted else {
                state = .failed(.hostNotFound)
                throw .hostNotFound
            }
        }
        self.route = route
        key = route.key
        state = .connecting(ConnectProgress(hops: route.hops))
        let pool = context.pool
        let user = self.user
        let task = Task { [weak self] () async throws -> any SSHConnection in
            try await pool.acquire(route, user: user) { event in self?.poolEvent(event) }
        }
        attempt = task
        do {
            let connection = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            attempt = nil
            guard state.isOpen else {
                pool.release(user: user, key: route.key)
                throw SessionFailure.ssh(.cancelled)
            }
            self.connection = connection
            state = .connected
        } catch {
            attempt = nil
            let failure: SessionFailure
            if let refusedKey {
                failure = .ssh(.hostKeyChanged(endpoint: refusedKey))
            } else if let typed = error as? SessionFailure {
                failure = typed
            } else {
                failure = sessionFailure(error)
            }
            pool.release(user: user, key: route.key)
            if state.isOpen { state = .failed(failure) }
            throw failure
        }
    }

    /// Answers the prompt shown in `state`.
    public func answer(_ answer: PromptAnswer) {
        guard case .waitingForUser(let prompt) = state else { return }
        self.answer(answer, to: prompt)
    }

    /// Answers `shown` if the session still waits for it.
    public func answer(_ answer: PromptAnswer, to shown: SessionPrompt) {
        guard let key, state == .waitingForUser(shown) else { return }
        context.pool.answer(answer, to: shown, key: key)
    }

    /// Runs `command` and passes standard output and standard error to `output` in arrival
    /// order. Returns the exit status. See `run(_:sudoPassword:streams:)`.
    public func run(_ command: String, output: @escaping @Sendable (Data) async -> Void) async throws -> Int32 {
        try await run(command, sudoPassword: nil) { _, chunk in await output(chunk) }
    }

    /// Runs `command` with the login shell under a /bin/sh wrapper, or on Windows with the
    /// default shell under a PowerShell wrapper, and names the stream of each chunk. The command
    /// gets no input. Output of a Windows command arrives as UTF-8. With `sudoPassword`, sudo is
    /// validated with it first and the command runs only if that succeeds; the password is sent
    /// only after /bin/sh started, and never reaches the command's stdin. On Windows a
    /// `sudoPassword` throws `CommandFailure.sudoUnsupported` before anything runs.
    ///
    /// Cancelling the caller ends the command's remote process group, or process tree on
    /// Windows, and waits up to about 20 seconds for the server to confirm it ended. Throws
    /// `CancellationError` once it did, `CommandFailure.stopUnconfirmed` when it did not, and
    /// `CommandFailure.shellUnavailable` when the host could not start the wrapper.
    public func run(
        _ command: String, sudoPassword: String? = nil,
        streams output: @escaping @Sendable (CommandOutputStream, Data) async -> Void
    ) async throws -> Int32 {
        try await run(command, sudoPassword: sudoPassword, validate: RemoteCommandScript.sudoValidation, streams: output)
    }

    func run(
        _ command: String, sudoPassword: String?, validate: String,
        streams output: @escaping @Sendable (CommandOutputStream, Data) async -> Void
    ) async throws -> Int32 {
        guard connection != nil, state == .connected else { throw SSHError.connectionLost }
        let platform = await platform()
        guard let connection, state == .connected else { throw SSHError.connectionLost }
        let invocation: RemoteInvocation
        if let host = platform.windows {
            guard sudoPassword == nil else { throw CommandFailure.sudoUnsupported }
            invocation = .windows(command, host: host)
        } else {
            invocation = .posix(sudoPassword == nil
                ? RemoteCommandScript.plain(command) : RemoteCommandScript.primed(command, validate: validate))
        }
        let id = UUID()
        let task = Task {
            try await Self.execute(invocation, password: sudoPassword, on: connection, output: output)
        }
        commands[id] = task
        defer { commands[id] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The platform of the host, probed once per pooled connection and shared by every user
    /// of that connection. `.unknown` while the session is not connected.
    public func platform() async -> RemotePlatform {
        await platformReport()?.platform ?? .unknown
    }

    /// The platform and the OS name of the host, or nil while the session is not connected.
    public func platformReport() async -> PlatformReport? {
        guard let key, state == .connected else { return nil }
        return await context.pool.platform(for: key)
    }

    private nonisolated static func execute(
        _ invocation: RemoteInvocation, password: String?, on connection: any SSHConnection,
        output: @escaping @Sendable (CommandOutputStream, Data) async -> Void
    ) async throws -> Int32 {
        try Task.checkCancellation()
        let stream = try await connection.execStream(invocation.execLine)
        let run = RemoteRun()
        // Reads go on in a task of their own: a cancelled read would lose the process report
        // that the stop needs.
        let pump = Task.detached {
            try await pump(stream, run: run, invocation: invocation, password: password, output: output)
        }
        let outcome: Result<Int32, any Error> = await withTaskCancellationHandler {
            do {
                return .success(try await pump.value)
            } catch {
                return .failure(error)
            }
        } onCancel: {
            run.requestStop {
                let result: RemoteStopResult
                switch await run.started(within: invocation.startLimit) {
                case .some(.some(let process)): result = await invocation.stop(process, on: connection)
                case .some(.none): result = .notStarted
                case .none: result = .unconfirmed
                }
                await stream.cancel()
                return result
            }
        }
        if let stop = run.stop {
            switch await stop.value {
            case .stopped, .notStarted: throw CancellationError()
            case .unconfirmed: throw CommandFailure.stopUnconfirmed
            }
        }
        return try outcome.get()
    }

    private nonisolated static func pump(
        _ stream: any SSHExecStream, run: RemoteRun, invocation: RemoteInvocation, password: String?,
        output: @escaping @Sendable (CommandOutputStream, Data) async -> Void
    ) async throws -> Int32 {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try? await stream.write(Data(invocation.input.utf8))
                if let password, await run.started() != nil {
                    try? await stream.write(Data((password + "\n").utf8))
                }
                await stream.closeInput()
            }
            group.addTask {
                var decoder = invocation.decoder()
                while let chunk = try await stream.readStdout() {
                    let text = decoder.feed(chunk)
                    if !text.isEmpty, !run.isStopping { await output(.stdout, text) }
                }
                let rest = decoder.finish()
                if !rest.isEmpty, !run.isStopping { await output(.stdout, rest) }
            }
            group.addTask {
                defer { run.decide(nil) }
                var parser = RemoteMarkerParser()
                var trailer = invocation.exitTrailer()
                var decoder = invocation.decoder()
                while let chunk = try await stream.readStderr() {
                    var (rest, decided) = parser.feed(chunk)
                    if let decided { run.decide(decided) }
                    if var current = trailer {
                        rest = current.feed(rest)
                        trailer = current
                    }
                    let text = decoder.feed(rest)
                    if !text.isEmpty, !run.isStopping { await output(.stderr, text) }
                }
                var held = parser.end()
                if var last = trailer {
                    held = last.feed(held) + last.finish()
                    run.reportedExit = last.status
                }
                let rest = decoder.feed(held) + decoder.finish()
                if !rest.isEmpty, !run.isStopping { await output(.stderr, rest) }
            }
            try await group.waitForAll()
        }
        let status = try await stream.exitStatus()
        guard run.reported != nil else { throw CommandFailure.shellUnavailable }
        return run.reportedExit ?? status
    }

    /// A new SFTP client on the session's connection. The caller closes it.
    public func openFiles() async throws -> SFTPClient {
        guard let connection, state == .connected else { throw SSHError.connectionLost }
        let channel = try await connection.openSubsystem("sftp")
        let client = SFTPClient(
            channel: SubsystemSFTPChannel(channel: channel),
            configuration: SFTPClientConfiguration(stallTimeout: .seconds(30)))
        do {
            try await client.start()
        } catch {
            await client.close()
            throw error
        }
        return client
    }

    /// Gives up the session's place on the connection. Commands in flight fail.
    public func close() {
        guard state.isOpen else { return }
        state = .closed
        finish()
    }

    /// Keeps the session's place on the connection until cancelled commands finished their
    /// remote stop, which needs the connection.
    private func finish() {
        attempt?.cancel()
        attempt = nil
        let running = Array(commands.values)
        cancelCommands()
        connection = nil
        guard let key else { return }
        let pool = context.pool
        let user = self.user
        guard !running.isEmpty else {
            pool.release(user: user, key: key)
            return
        }
        Task { @MainActor in
            for command in running { _ = await command.result }
            pool.release(user: user, key: key)
        }
    }

    public func cancelCommands() {
        for command in commands.values { command.cancel() }
    }

    private func poolEvent(_ event: PoolEvent) {
        switch event {
        case .progress(let progress, let prompt):
            guard state.isOpen, state != .connected else { return }
            if case .hostKeyChanged(let hop, _, _, _) = prompt, rules.rejectsChangedHostKey {
                refusedKey = hop.endpoint
                attempt?.cancel()
                return
            }
            state = prompt.map { .waitingForUser($0) } ?? .connecting(progress)
        case .lost(let error):
            guard state == .connected else { return }
            cancelCommands()
            state = .failed(.ssh(error))
            connection = nil
            onLost?(self)
        }
    }
}

extension SessionEngine {
    /// A command session that the caller connects and closes. The engine does not list it.
    /// `admits` sees the resolved route before any connection starts; false fails the
    /// session with `hostNotFound`.
    public func commandSession(
        for target: ConnectTarget, id: UUID = UUID(), rules: CommandPromptRules = CommandPromptRules(),
        admits: (@MainActor (ConnectionRoute) async -> Bool)? = nil
    ) -> CommandSession {
        CommandSession(id: id, target: target, rules: rules, context: context, admits: admits)
    }
}
