import Foundation
import Observation
import TermosCore
import TermosSSH
import TermosStore

/// Why a forward is not running. Each case has a localization key.
public enum ForwardFailure: Error, Sendable, Equatable {
    /// One rule could not listen. `port` is the requested port. `holder` is the
    /// local process that holds the port, when known.
    case rule(id: UUID, reason: SSHForwardFailure, port: Int, holder: SSHPortHolder? = nil)
    case connection(SessionFailure)
    /// The stored rules could not be read.
    case rulesCorrupt
    case noRules

    public var messageKey: String {
        switch self {
        case .rule(_, let reason, _, _): SSHError.forwardFailed(reason).messageKey
        case .connection(let failure): failure.messageKey
        case .rulesCorrupt: "forward.error.rulesCorrupt"
        case .noRules: "forward.error.noRules"
        }
    }
}

public enum ForwardState: Sendable, Equatable {
    case inactive
    case starting(ConnectProgress)
    /// The connection waits for a host key decision or a secret.
    case waitingForUser(SessionPrompt)
    /// Listening. `ports` maps each rule to the port that listens, which differs from the
    /// stored one for a remote rule with port 0.
    case active(ports: [UUID: Int], since: Date)
    case reconnecting(attempt: Int, nextRetry: Date?)
    case failed(ForwardFailure)

    public var isRunning: Bool {
        switch self {
        case .inactive, .failed: false
        case .starting, .waitingForUser, .active, .reconnecting: true
        }
    }
}

/// Runs stored forwards on shared connections.
@MainActor
@Observable
public final class ForwardEngine {
    public private(set) var states: [UUID: ForwardState] = [:]
    @ObservationIgnored private var runners: [UUID: ForwardRunner] = [:]
    @ObservationIgnored private let context: SessionContext
    /// Forwards stopped by a screen lock, restarted on unlock.
    @ObservationIgnored private var suspended: [UUID: ForwardSnapshot]?
    /// Counts intent changes. Take it before reading the records that go to `sync`.
    @ObservationIgnored public private(set) var intentMark = 0
    @ObservationIgnored private var intentMarks: [UUID: Int] = [:]
    @ObservationIgnored private var withdrawals: [UUID: Task<Void, Never>] = [:]

    init(context: SessionContext) {
        self.context = context
    }

    public func state(of id: UUID) -> ForwardState {
        states[id] ?? .inactive
    }

    /// Forwards that run or try to.
    public var runningCount: Int { states.values.filter(\.isRunning).count }

    /// Starts the enabled forwards that should start at launch: an `always` override, or
    /// `followGlobal` when `restoreAtLaunch` is on.
    public func restore(_ forwards: [ForwardSnapshot], restoreAtLaunch: Bool) {
        for forward in forwards where Self.startsAtLaunch(forward, restoreAtLaunch: restoreAtLaunch) {
            start(forward)
        }
    }

    public static func startsAtLaunch(_ forward: ForwardSnapshot, restoreAtLaunch: Bool) -> Bool {
        guard forward.enabled else { return false }
        switch forward.autoStart {
        case .always: return true
        case .never: return false
        case .followGlobal: return restoreAtLaunch
        }
    }

    /// Follows a change of stored intent: an enabled forward starts, a disabled one stops.
    public func intentChanged(_ forward: ForwardSnapshot) {
        intentMark += 1
        intentMarks[forward.id] = intentMark
        if forward.enabled {
            if let runner = runners[forward.id], runner.record == forward, state(of: forward.id).isRunning { return }
            start(forward)
        } else {
            stop(forward.id)
        }
    }

    /// Restarts running forwards whose stored record changed and stops deleted ones. `mark` is
    /// the `intentMark` from before the records were read: a forward whose intent changed later
    /// is left alone, because its record here may be older than that change.
    public func sync(_ forwards: [ForwardSnapshot], asOf mark: Int) {
        let byID = Dictionary(forwards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        intentMarks = intentMarks.filter { $0.value > mark }
        let newer = Set(intentMarks.keys)
        if let suspended {
            self.suspended = suspended.compactMapValues { previous in
                if newer.contains(previous.id) { return previous }
                guard let current = byID[previous.id], current.enabled else { return nil }
                return current
            }
        }
        for (id, runner) in runners where !newer.contains(id) {
            guard let record = byID[id] else {
                stop(id)
                states[id] = nil
                continue
            }
            if !record.enabled {
                stop(id)
            } else if Self.runtimeDiffers(runner.record, record), state(of: id).isRunning {
                start(record)
            }
        }
        for id in states.keys where byID[id] == nil && !newer.contains(id) {
            states[id] = nil
        }
    }

    static func runtimeDiffers(_ old: ForwardSnapshot, _ new: ForwardSnapshot) -> Bool {
        old.kind != new.kind || old.rules != new.rules || old.hostID != new.hostID
    }

    public func start(_ forward: ForwardSnapshot) {
        guard suspended == nil else {
            if forward.enabled { suspended?[forward.id] = forward }
            return
        }
        stopRunner(forward.id)
        let runner = ForwardRunner(record: forward, context: context, after: withdrawals[forward.id]) { [weak self] state in
            self?.states[forward.id] = state
        }
        runners[forward.id] = runner
        runner.start()
    }

    public func stop(_ id: UUID) {
        suspended?[id] = nil
        stopRunner(id)
    }

    private func stopRunner(_ id: UUID) {
        if let runner = runners[id] { withdrawals[id] = runner.stop() }
        runners[id] = nil
        states[id] = .inactive
    }

    public func retry(_ id: UUID) {
        guard let runner = runners[id] else { return }
        start(runner.record)
    }

    /// Answers the prompt the forward waits for now.
    public func answer(_ answer: PromptAnswer, for id: UUID) {
        guard case .waitingForUser(let prompt) = state(of: id) else { return }
        self.answer(answer, to: prompt, for: id)
    }

    /// Answers `shown` if the forward still waits for it.
    public func answer(_ answer: PromptAnswer, to shown: SessionPrompt, for id: UUID) {
        guard state(of: id) == .waitingForUser(shown) else { return }
        runners[id]?.answer(answer, to: shown)
    }

    func retryNow() {
        for runner in runners.values { runner.retryNow() }
    }

    func suspendAll() {
        guard suspended == nil else { return }
        let records = runners.values.filter { $0.isRunning }.map(\.record)
        suspended = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        for record in records { stopRunner(record.id) }
    }

    func resumeSuspended() {
        let records = suspended ?? [:]
        suspended = nil
        for record in records.values { start(record) }
    }

    public func stopAll() {
        suspended = nil
        for id in Array(runners.keys) { stop(id) }
    }

    /// True when a rule listens on an address other hosts can reach. For a remote rule the
    /// server's GatewayPorts setting has the final word.
    public static func exposesBeyondLoopback(_ forward: ForwardSnapshot) -> Bool {
        forward.rules.contains { !isLoopback($0.bindAddress) }
    }

    /// True for an empty address, localhost and the loopback addresses.
    public static func isLoopback(_ address: String) -> Bool {
        let text = address.trimmingCharacters(in: .whitespaces).lowercased()
        return text.isEmpty || text == "localhost" || text == "::1" || text == "[::1]" || text.hasPrefix("127.")
    }

    static func bind(_ address: String) -> SSHBindAddress {
        let text = address.trimmingCharacters(in: .whitespaces)
        if text.isEmpty || text.lowercased() == "localhost" || text == "127.0.0.1" { return .loopback }
        if text.hasPrefix("["), text.hasSuffix("]") { return .address(String(text.dropFirst().dropLast())) }
        return .address(text)
    }

    static func sshForward(kind: ForwardKind, rule: ForwardRule) -> SSHPortForward {
        let bind = bind(rule.bindAddress)
        let host = rule.destinationHost?.trimmingCharacters(in: .whitespaces) ?? ""
        let port = rule.destinationPort ?? 0
        switch kind {
        case .local:
            return .local(bind: bind, port: rule.listenPort, host: host, hostPort: port)
        case .remote:
            return .remote(bind: bind, port: rule.listenPort, host: host, hostPort: port)
        case .dynamic:
            return .dynamic(bind: bind, port: rule.listenPort)
        }
    }
}

/// One running forward and its reconnection.
@MainActor
final class ForwardRunner {
    let record: ForwardSnapshot
    let id = UUID()
    private let context: SessionContext
    private let report: (ForwardState) -> Void
    private var task: Task<Void, Never>?
    private var key: RouteKey?
    private var connection: (any SSHConnection)?
    private var added: [SSHPortForward] = []
    private var installing = false
    /// Ends when the listeners of this runner and of those it replaced are withdrawn. The same
    /// listener installed before that would be removed by the late withdrawal.
    private var withdrawal: Task<Void, Never>?
    private var backoff: BackoffCounter
    private var activeSince: Date?
    private var reconnecting = false
    private var lastLoss: SSHError = .connectionLost
    private let retrySignal = RetrySignal()
    private var stopped = false
    private(set) var state: ForwardState = .inactive {
        didSet { report(state) }
    }

    init(
        record: ForwardSnapshot, context: SessionContext, after withdrawal: Task<Void, Never>?,
        report: @escaping (ForwardState) -> Void
    ) {
        self.withdrawal = withdrawal
        self.record = record
        self.context = context
        self.report = report
        backoff = BackoffCounter(policy: context.forwardPolicy)
    }

    var isRunning: Bool { state.isRunning }

    func start() {
        task = Task { [weak self] in await self?.firstStart() }
    }

    func answer(_ answer: PromptAnswer, to prompt: SessionPrompt) {
        guard let key else { return }
        context.pool.answer(answer, to: prompt, key: key)
    }

    func retryNow() { retrySignal.fire() }

    /// Returns the withdrawal that a runner replacing this one waits for.
    @discardableResult
    func stop() -> Task<Void, Never>? {
        stopped = true
        // A listener still being installed is withdrawn by the activation itself.
        let activating = installing ? task : nil
        task?.cancel()
        task = nil
        teardown(after: activating)
        state = .inactive
        return withdrawal
    }

    private func teardown(after activating: Task<Void, Never>? = nil) {
        let connection = self.connection
        let forwards = added
        let key = self.key
        let user = id
        let pool = context.pool
        self.connection = nil
        added = []
        activeSince = nil
        guard let key else { return }
        guard let connection, !forwards.isEmpty || activating != nil else {
            pool.release(user: user, key: key)
            return
        }
        // Cancel before release: when a session shares the connection it stays open.
        let earlier = withdrawal
        withdrawal = Task {
            await earlier?.value
            await activating?.value
            for forward in forwards { try? await connection.cancelForward(forward) }
            await MainActor.run { pool.release(user: user, key: key) }
        }
    }

    private func firstStart() async {
        reconnecting = false
        state = .starting(ConnectProgress(hops: []))
        do {
            try await activate()
        } catch {
            guard !Task.isCancelled, !stopped else { return }
            teardown()
            state = .failed(failure(error))
        }
    }

    private func reconnectLoop() async {
        reconnecting = true
        while !Task.isCancelled, !stopped {
            guard let attempt = backoff.next() else {
                state = .failed(.connection(.reconnectGaveUp(lastLoss)))
                return
            }
            let delay = context.forwardPolicy.delay(forAttempt: attempt, random: context.clock.random())
            state = .reconnecting(attempt: attempt, nextRetry: context.clock.now.addingTimeInterval(delay.seconds))
            await retrySignal.pause(delay, clock: context.clock)
            guard !Task.isCancelled, !stopped else { return }
            state = .reconnecting(attempt: attempt, nextRetry: nil)
            do {
                try await activate()
                return
            } catch {
                guard !Task.isCancelled, !stopped else { return }
                teardown()
                let failure = failure(error)
                guard case .connection(let reason) = failure, let ssh = reason.sshError,
                    ReconnectPolicy.isRetryable(ssh)
                else {
                    state = .failed(failure)
                    return
                }
                lastLoss = ssh
            }
        }
    }

    private func failure(_ error: any Error) -> ForwardFailure {
        if let failure = error as? ForwardFailure { return failure }
        return .connection(sessionFailure(error))
    }

    private func activate() async throws {
        guard !record.rulesCorrupt else { throw ForwardFailure.rulesCorrupt }
        guard !record.rules.isEmpty else { throw ForwardFailure.noRules }
        let route = try await context.resolver.route(for: .host(record.hostID))
        try Task.checkCancellation()
        key = route.key
        if !reconnecting { state = .starting(ConnectProgress(hops: route.hops)) }
        let connection = try await context.pool.acquire(route, user: id) { [weak self] event in
            self?.poolEvent(event)
        }
        try Task.checkCancellation()
        self.connection = connection
        await withdrawal?.value
        try Task.checkCancellation()
        var ports: [UUID: Int] = [:]
        installing = true
        defer { installing = false }
        for rule in record.rules {
            let forward = ForwardEngine.sshForward(kind: record.kind, rule: rule)
            do {
                let active = try await connection.addForward(forward)
                guard !stopped, !Task.isCancelled else {
                    // stop() withdrew only the listeners it knew of. The task is cancelled, so the
                    // withdrawal runs in a task of its own.
                    await Task { try? await connection.cancelForward(forward) }.value
                    throw CancellationError()
                }
                added.append(forward)
                ports[rule.id] = active.port
            } catch SSHError.forwardFailed(let reason) {
                throw ForwardFailure.rule(id: rule.id, reason: reason, port: rule.listenPort)
            } catch SSHError.localPortInUse(_, let holder) {
                throw ForwardFailure.rule(id: rule.id, reason: .localPortInUse, port: rule.listenPort, holder: holder)
            }
            try Task.checkCancellation()
        }
        let now = context.clock.now
        activeSince = now
        reconnecting = false
        state = .active(ports: ports, since: now)
        if let forwards = context.forwards {
            let id = record.id
            Task { _ = try? await forwards.markConnected(id) }
        }
    }

    private func poolEvent(_ event: PoolEvent) {
        switch event {
        case .progress(let progress, let prompt):
            if case .active = state { return }
            if let prompt {
                state = .waitingForUser(prompt)
            } else if reconnecting {
                state = .reconnecting(attempt: backoff.attempt, nextRetry: nil)
            } else {
                state = .starting(progress)
            }
        case .lost(let error):
            guard case .active = state else { return }
            lastLoss = error
            backoff.noteLoss(connectedSince: activeSince, now: context.clock.now)
            connection = nil
            added = []
            activeSince = nil
            task?.cancel()
            task = Task { [weak self] in await self?.reconnectLoop() }
        }
    }
}
