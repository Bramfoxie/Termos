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
    /// order. `stdin` is written and then closed. Returns the exit status. Cancelling the
    /// caller ends the remote command.
    public func run(
        _ command: String, stdin: Data?, output: @escaping @Sendable (Data) async -> Void
    ) async throws -> Int32 {
        try await run(command, stdin: stdin) { _, chunk in await output(chunk) }
    }

    /// Runs `command` as `run(_:stdin:output:)` does and names the stream of each chunk.
    public func run(
        _ command: String, stdin: Data?, streams output: @escaping @Sendable (CommandOutputStream, Data) async -> Void
    ) async throws -> Int32 {
        guard let connection, state == .connected else { throw SSHError.connectionLost }
        let id = UUID()
        let task = Task {
            try await Self.execute(command, stdin: stdin, on: connection, output: output)
        }
        commands[id] = task
        defer { commands[id] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func execute(
        _ command: String, stdin: Data?, on connection: any SSHConnection,
        output: @escaping @Sendable (CommandOutputStream, Data) async -> Void
    ) async throws -> Int32 {
        try Task.checkCancellation()
        let stream = try await connection.execStream(command)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    if let stdin, !stdin.isEmpty { try? await stream.write(stdin) }
                    await stream.closeInput()
                }
                group.addTask {
                    while let chunk = try await stream.readStdout() { await output(.stdout, chunk) }
                }
                group.addTask {
                    while let chunk = try await stream.readStderr() { await output(.stderr, chunk) }
                }
                try await group.waitForAll()
            }
            try Task.checkCancellation()
            return try await stream.exitStatus()
        } onCancel: {
            Task { await stream.cancel() }
        }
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

    private func finish() {
        attempt?.cancel()
        attempt = nil
        cancelCommands()
        connection = nil
        if let key { context.pool.release(user: user, key: key) }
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
