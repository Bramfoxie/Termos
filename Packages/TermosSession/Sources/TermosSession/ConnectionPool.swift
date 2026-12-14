import Foundation
import TermosCore
import TermosSSH

/// What a pool user learns about its connection.
enum PoolEvent: Sendable, Equatable {
    case progress(ConnectProgress, prompt: SessionPrompt?)
    /// The connection ended without the user releasing it.
    case lost(SSHError)
}

/// Opens one SSH connection per route key and shares it between every session and forward
/// that uses the same route. The connection closes when its last user releases it.
@MainActor
public final class ConnectionPool {
    private final class Entry {
        let key: RouteKey
        let hostID: UUID?
        let attempt: ConnectAttempt
        var task: Task<any SSHConnection, any Error>?
        var connection: (any SSHConnection)?
        var users: [UUID: (PoolEvent) -> Void] = [:]
        var monitor: Task<Void, Never>?
        var platform: Task<PlatformReport, Never>?

        init(key: RouteKey, hostID: UUID?, attempt: ConnectAttempt) {
            self.key = key
            self.hostID = hostID
            self.attempt = attempt
        }
    }

    let transport: any SSHTransport
    let resolver: any RouteResolving
    let saver: (any SecretSaving)?
    private var entries: [RouteKey: Entry] = [:]
    /// Connections being closed, so a shutdown can wait for them.
    private var closing: [UUID: Task<Void, Never>] = [:]
    private let log = AppLog(category: .ssh)
    /// The platform last probed for each saved host.
    public let platforms = RemotePlatformBook()

    public init(transport: any SSHTransport, resolver: any RouteResolving, saver: (any SecretSaving)? = nil) {
        self.transport = transport
        self.resolver = resolver
        self.saver = saver
    }

    /// Open connections, counted once per route.
    public var connectionCount: Int { entries.values.filter { $0.connection != nil }.count }

    /// Returns the shared connection for `route`, connecting when none exists. While the
    /// attempt runs, `onEvent` receives progress and prompts; afterwards it receives a loss.
    /// Cancelling the caller releases its place and cancels the attempt when nobody else waits.
    func acquire(
        _ route: ConnectionRoute, user: UUID, onEvent: @escaping (PoolEvent) -> Void
    ) async throws -> any SSHConnection {
        let key = route.key
        let entry: Entry
        if let existing = entries[key] {
            entry = existing
        } else {
            entry = makeEntry(route)
        }
        entry.users[user] = onEvent
        if let connection = entry.connection { return connection }
        onEvent(.progress(entry.attempt.progress, prompt: entry.attempt.prompt))
        guard let task = entry.task else { throw SSHError.connectionLost }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.release(user: user, key: key) }
        }
    }

    /// The live connection of a route, if one is open.
    func connection(for key: RouteKey) -> (any SSHConnection)? {
        entries[key]?.connection
    }

    /// The platform and OS name of the open connection of `key`, probed on the first request
    /// and kept for the life of the connection. Nil when no connection is open. The probe runs
    /// only on request, so a connection that only carries forwards runs no command.
    func platform(for key: RouteKey) async -> PlatformReport? {
        guard let entry = entries[key], let connection = entry.connection else { return nil }
        let probe: Task<PlatformReport, Never>
        if let running = entry.platform {
            probe = running
        } else {
            probe = Task { await PlatformProbe.detect(on: connection) }
            entry.platform = probe
        }
        let report = await probe.value
        if let hostID = entry.hostID { platforms.record(report.platform, forHost: hostID) }
        return report
    }

    func answer(_ answer: PromptAnswer, to prompt: SessionPrompt, key: RouteKey) {
        entries[key]?.attempt.answer(answer, to: prompt)
    }

    func prompt(for key: RouteKey) -> SessionPrompt? {
        entries[key]?.attempt.prompt
    }

    /// Gives up `user`'s place. The connection closes, or the attempt is cancelled, when no
    /// user remains.
    func release(user: UUID, key: RouteKey) {
        guard let entry = entries[key], entry.users.removeValue(forKey: user) != nil else { return }
        guard entry.users.isEmpty else { return }
        entries[key] = nil
        entry.attempt.cancelPrompt()
        entry.task?.cancel()
        entry.monitor?.cancel()
        entry.platform?.cancel()
        if let connection = entry.connection {
            retire(connection)
        }
    }

    /// Treats the connection of `key` as lost, for example after a failed liveness probe.
    func invalidate(_ key: RouteKey, reason: SSHError = .connectionLost) {
        guard let entry = entries[key], entry.connection != nil else { return }
        lose(entry, reason: reason)
    }

    /// A command that every login shell runs with status 0: sh and its relatives, csh, fish,
    /// cmd.exe and PowerShell. `true` is no command in cmd.exe or PowerShell, so it would mark a
    /// live Windows connection as lost.
    static let livenessCommand = "exit 0"

    /// Runs a cheap command on every open connection and treats the ones that fail to
    /// answer within `timeout` as lost. A result only applies to the entry it probed, so a
    /// connection that replaced it meanwhile stays.
    func probeAll(timeout: TimeInterval) async {
        // The probed connections stay referenced here, so their identities cannot be reused.
        let open = entries.values.compactMap { entry in entry.connection.map { (entry.key, $0) } }
        let probed = Dictionary(open, uniquingKeysWith: { first, _ in first })
        await withTaskGroup(of: (RouteKey, Bool).self) { group in
            for (key, connection) in open {
                group.addTask {
                    let result = try? await connection.exec(Self.livenessCommand, stdin: nil, timeout: timeout)
                    return (key, result?.exitStatus == 0)
                }
            }
            for await (key, alive) in group where !alive {
                guard let entry = entries[key], let current = entry.connection, let connection = probed[key],
                      current as AnyObject === connection as AnyObject else { continue }
                lose(entry, reason: .connectionLost)
            }
        }
    }

    /// Closes every connection, waiting at most until `deadline`.
    public func closeAll(deadline: Duration) async {
        for entry in entries.values {
            entry.attempt.cancelPrompt()
            entry.task?.cancel()
            entry.monitor?.cancel()
            entry.platform?.cancel()
        entry.platform?.cancel()
            if let connection = entry.connection {
                retire(connection)
            }
        }
        entries.removeAll()
        let pending = Array(closing.values)
        closing.removeAll()
        // Awaiting a task's value ignores cancellation, so a task group would wait for a
        // close that never returns. The race resumes on whichever side finishes first.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let race = Race(continuation)
            Task {
                for task in pending { await task.value }
                race.finish()
            }
            Task {
                try? await Task.sleep(for: deadline)
                race.finish()
            }
        }
    }

    private func retire(_ connection: any SSHConnection) {
        let id = UUID()
        closing[id] = Task { [weak self] in
            await connection.close()
            await MainActor.run { _ = self?.closing.removeValue(forKey: id) }
        }
    }

    private func makeEntry(_ route: ConnectionRoute) -> Entry {
        let key = route.key
        let attempt = ConnectAttempt(route: route)
        let entry = Entry(key: key, hostID: route.target.hostID, attempt: attempt)
        entries[key] = entry
        attempt.onChange = { [weak entry] in
            guard let entry else { return }
            let event = PoolEvent.progress(entry.attempt.progress, prompt: entry.attempt.prompt)
            for user in entry.users.values { user(event) }
        }
        let transport = transport
        let resolver = resolver
        entry.task = Task { [weak self, weak attempt] in
            do {
                let target = route.target
                var jumps: [SSHJumpHost] = []
                for hop in route.jumps {
                    jumps.append(
                        SSHJumpHost(endpoint: hop.endpoint, credentials: try await resolver.credentials(for: hop)))
                }
                let credentials = try await resolver.credentials(for: target)
                let weakAttempt = WeakBox(attempt)
                let connection = try await transport.connect(
                    to: target.endpoint, credentials: credentials, jumpHosts: jumps,
                    promptHandler: { prompt in
                        guard let attempt = await weakAttempt.value else { return .decline }
                        return await attempt.handle(prompt)
                    },
                    onProgress: { state in
                        Task { @MainActor in weakAttempt.value?.noteState(state) }
                    })
                self?.connected(connection, entry: entry)
                return connection
            } catch {
                self?.failed(entry)
                throw error
            }
        }
        return entry
    }

    private func connected(_ connection: any SSHConnection, entry: Entry) {
        guard entries[entry.key] === entry, !entry.users.isEmpty else {
            retire(connection)
            return
        }
        entry.connection = connection
        entry.monitor = Task { [weak self, weak entry] in
            for await state in connection.state {
                guard case .disconnected(let reason) = state else { continue }
                let error: SSHError
                switch reason {
                case .closed, .cancelled: error = .connectionLost
                case .lost(let cause): error = cause
                }
                await MainActor.run {
                    guard let self, let entry else { return }
                    self.lose(entry, reason: error)
                }
                return
            }
        }
        if let saver {
            let saves = entry.attempt.saves
            Task { [log] in
                for save in saves {
                    do {
                        try await saver.save(save.secret, identity: save.identity)
                    } catch {
                        log.logger.error("Saving a typed secret failed: \(String(describing: error), privacy: .public)")
                    }
                }
            }
        }
    }

    private func failed(_ entry: Entry) {
        if entries[entry.key] === entry { entries[entry.key] = nil }
    }

    private func lose(_ entry: Entry, reason: SSHError) {
        guard entries[entry.key] === entry else { return }
        entries[entry.key] = nil
        entry.monitor?.cancel()
        entry.platform?.cancel()
        if let connection = entry.connection {
            retire(connection)
        }
        let users = entry.users.values
        entry.users.removeAll()
        for user in users { user(.lost(reason)) }
    }
}

/// A weak reference to a main actor object that sendable closures can carry.
final class WeakBox<Value: AnyObject>: Sendable {
    @MainActor weak var value: Value?

    @MainActor init(_ value: Value?) {
        self.value = value
    }
}

/// Resumes a continuation once, from whichever caller comes first.
private final class Race: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func finish() {
        let pending = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume()
    }
}
