import Foundation
import Observation
import TermosCore
import TermosSSH
import TermosStore

/// One terminal tab: a shell on a shared connection, its state and its reconnection.
///
/// The terminal attaches to `io` once and keeps it for the life of the tab. New shells
/// after a loss or a retry are swapped in behind it.
@MainActor
@Observable
public final class Session: Identifiable {
    public let id: UUID
    public let target: ConnectTarget
    public private(set) var state: SessionState
    public private(set) var route: ConnectionRoute?
    public let openedAt: Date
    /// When the current shell started, nil while no shell runs.
    public private(set) var connectedAt: Date?
    /// The remote OS name, when detected after the first connect.
    public private(set) var detectedOS: String?
    /// The os-release ID and ID_LIKE values detected with the OS name.
    public private(set) var detectedOSID: String?
    public private(set) var detectedOSIDLike: String?
    /// Shells started in this tab after the first one.
    public private(set) var reconnectCount = 0
    public let io: SessionTerminalIO
    /// True after the server or the key rejected a secret the user typed; the next prompt
    /// of the same kind should say so.
    public private(set) var secretRejected = false
    /// Where a failed connection attempt stopped: its route with `activeHop` at the hop that
    /// failed. Nil when no SSH attempt failed or a new attempt has started.
    public private(set) var failedAt: ConnectProgress?

    @ObservationIgnored private let context: SessionContext
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var key: RouteKey?
    @ObservationIgnored private var backoff: BackoffCounter
    @ObservationIgnored private var shellGeneration: Int?
    @ObservationIgnored private var shell: (any SSHShell)?
    @ObservationIgnored private var hadShell = false
    @ObservationIgnored private var reconnecting = false
    @ObservationIgnored private let retrySignal = RetrySignal()
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var secretPromptSeen = false
    /// Host keys the user trusted in this session. TermosSSH stores a trusted key only after
    /// the login succeeds, so the attempt after a mistyped password asks for the same key again.
    @ObservationIgnored private var trustedKeys: Set<TrustedKey> = []
    @ObservationIgnored private var userDeclined = false
    static let maximumSecretRetries = 3
    @ObservationIgnored private let log = AppLog(category: .ssh)
    /// Called after the user ended the remote shell or the terminal closed the IO.
    @ObservationIgnored var onFinished: ((Session) -> Void)?
    /// Called after the host record changed: the connection time or the detected OS was stored.
    @ObservationIgnored var onHostRecordChanged: ((Session) -> Void)?

    init(target: ConnectTarget, context: SessionContext, id: UUID = UUID()) {
        self.id = id
        self.target = target
        self.context = context
        openedAt = context.clock.now
        state = .connecting(ConnectProgress(hops: []))
        backoff = BackoffCounter(policy: context.sessionPolicy)
        io = SessionTerminalIO()
        io.onShellEnded = { [weak self] generation in
            Task { @MainActor in self?.shellEnded(generation) }
        }
        io.onClosed = { [weak self] in
            Task { @MainActor in self?.terminalClosed() }
        }
    }

    public var hostID: UUID? {
        if case .host(let id) = target { return id }
        return nil
    }

    /// The host label, or the address for a quick connect target.
    public var title: String {
        if let route { return route.target.name }
        switch target {
        case .address(let host, _, _): return host
        case .host: return ""
        }
    }

    /// The current prompt, if the session waits for the user.
    public var prompt: SessionPrompt? {
        if case .waitingForUser(let prompt, _) = state { return prompt }
        return nil
    }

    /// The `user@host` whose saved password `savedPassword()` reads, or nil when this tab's
    /// login has no saved password: a key login, a quick connect, or no connection yet.
    public var passwordLogin: String? {
        guard let hop = route?.target, hop.authMethod == .password, hop.hostID != nil else { return nil }
        return hop.address
    }

    /// The saved password of the login this tab connected with, read from the secret store
    /// on every call and never kept. It is the password of the target host, as for agent
    /// commands. Nil when the host or its login changed since the connection was made, so a
    /// password is never sent to a machine it was not saved for. Throws what the store throws.
    public func savedPassword() async throws -> String? {
        guard let hop = route?.target, hop.authMethod == .password, let hostID = hop.hostID,
            let hosts = context.hosts
        else { return nil }
        let secrets = try await hosts.connectionSecrets(for: hostID)
        guard secrets.host.authMethod == .password, secrets.username == hop.endpoint.username,
            secrets.host.hostname == hop.endpoint.host,
            secrets.host.port == hop.endpoint.port, let password = secrets.password, !password.isEmpty
        else { return nil }
        return password
    }

    func start() {
        guard task == nil, !closed else { return }
        task = Task { [weak self] in await self?.connectFirst() }
    }

    /// Answers the prompt shown now.
    public func answer(_ answer: PromptAnswer) {
        guard let prompt else { return }
        self.answer(answer, to: prompt)
    }

    /// Answers `shown` if the session still waits for it; an answer to an earlier prompt is dropped.
    public func answer(_ answer: PromptAnswer, to shown: SessionPrompt) {
        guard let key, prompt == shown else { return }
        // Declining a secret ends this session's attempt instead of answering the prompt:
        // the attempt may be shared with other sessions of the route, and a declined
        // keyboard-interactive challenge only moves the server on to the next one.
        if answer == .reject, let prompt, !prompt.isHostKey {
            disconnect()
            return
        }
        if answer == .reject { userDeclined = true }
        if answer == .trust, let prompt, let trusted = TrustedKey(prompt) { trustedKeys.insert(trusted) }
        context.pool.answer(answer, to: shown, key: key)
    }

    /// Connects again from a failed or disconnected state, with a fresh retry budget.
    public func retry() {
        guard !closed, !state.isLive else { return }
        backoff.reset()
        task?.cancel()
        state = .connecting(ConnectProgress(hops: route?.hops ?? []))
        task = Task { [weak self] in await self?.connectFirst() }
    }

    /// Skips the wait before the next reconnect attempt.
    public func retryNow() {
        retrySignal.fire()
    }

    /// Ends the shell and keeps the tab, for example when the screen locks.
    public func disconnect(_ end: SessionEnd = .disconnected) {
        guard !closed, state.isLive else { return }
        task?.cancel()
        task = nil
        if hadShell, shellGeneration != nil {
            io.inject(SessionMessages.line(context.messages.disconnected(context.clock.now)))
        }
        endShell()
        state = .disconnected(end)
    }

    /// Ends the session for good. The terminal should be disposed by its owner.
    public func close() {
        guard !closed else { return }
        closed = true
        task?.cancel()
        task = nil
        endShell()
        io.close()
        if state.isLive { state = .disconnected(.disconnected) }
    }

    private func endShell() {
        shellGeneration = nil
        shell = nil
        connectedAt = nil
        io.detach()
        releaseConnection()
    }

    private func releaseConnection() {
        if let key { context.pool.release(user: id, key: key) }
    }

    private func connectFirst() async {
        reconnecting = false
        failedAt = nil
        state = .connecting(ConnectProgress(hops: route?.hops ?? []))
        var retries = 0
        while true {
            secretPromptSeen = false
            userDeclined = false
            do {
                try await connectOnce()
                secretRejected = false
                return
            } catch {
                guard !Task.isCancelled, !closed else { return }
                releaseConnection()
                let failure = sessionFailure(error)
                // OpenSSH asks once per attempt, so a mistyped secret ends the attempt.
                // A new attempt shows the prompt again.
                if secretPromptSeen, !userDeclined, retries < Self.maximumSecretRetries,
                    Self.rejectsTypedSecret(failure)
                {
                    retries += 1
                    secretRejected = true
                    continue
                }
                secretRejected = false
                failedAt = Self.stop(of: failure, in: state)
                state = .failed(failure)
                return
            }
        }
    }

    /// The progress of `state` with the hop that `failure` belongs to: the hop the error
    /// names, such as the one a proxy could not reach, else the hop the attempt worked on.
    private static func names(_ endpoint: SSHEndpoint, _ error: SSHError) -> Bool {
        switch error {
        case .proxyFailed(_, let target): target == endpoint
        case .dnsFailure(let host): host == endpoint.host
        case .connectionRefused(let failed), .timedOut(let failed), .connectionClosed(let failed),
            .networkUnreachable(let failed), .authenticationFailed(let failed),
            .tooManyAuthenticationFailures(let failed), .authenticationMethodsUnsupported(let failed, _),
            .hostKeyRejected(let failed), .hostKeyChanged(let failed):
            failed == endpoint
        default: false
        }
    }

    static func stop(of failure: SessionFailure, in state: SessionState) -> ConnectProgress? {
        guard let error = failure.sshError else { return nil }
        var progress: ConnectProgress
        switch state {
        case .connecting(let current), .waitingForUser(_, let current): progress = current
        default: return nil
        }
        guard !progress.hops.isEmpty else { return nil }
        if let index = progress.hops.firstIndex(where: { Self.names($0.endpoint, error) }) {
            progress.activeHop = index
        }
        progress.activeHop = min(progress.activeHop ?? 0, progress.hops.count - 1)
        return progress
    }

    static func rejectsTypedSecret(_ failure: SessionFailure) -> Bool {
        switch failure {
        case .ssh(.authenticationFailed), .ssh(.keyLoadFailed(.wrongPassphrase)): true
        default: false
        }
    }

    private func reconnectLoop(after loss: SSHError) async {
        reconnecting = true
        guard !Task.isCancelled, !closed else { return }
        await reconnect(
            after: loss, policy: context.sessionPolicy, clock: context.clock, signal: retrySignal,
            nextAttempt: { backoff.next() },
            isStopped: { Task.isCancelled || closed },
            waiting: { state = .reconnecting(attempt: $0, nextRetry: $1) },
            gaveUp: { state = .failed(.reconnectGaveUp($0)) },
            attempt: { await reconnectOnce() })
    }

    /// The loss to try again after, nil when the session is connected or ends here.
    private func reconnectOnce() async -> SSHError? {
        do {
            try await connectOnce()
            return nil
        } catch {
            guard !Task.isCancelled, !closed else { return nil }
            releaseConnection()
            let failure = sessionFailure(error)
            guard let ssh = failure.sshError, ReconnectPolicy.isRetryable(ssh) else {
                state = .failed(failure)
                return nil
            }
            return ssh
        }
    }

    private func connectOnce() async throws {
        let route = try await context.resolver.route(for: target)
        try Task.checkCancellation()
        if let key, key != route.key { context.pool.release(user: id, key: key) }
        self.route = route
        key = route.key
        if !reconnecting { state = .connecting(ConnectProgress(hops: route.hops)) }
        let connection = try await context.pool.acquire(route, user: id) { [weak self] event in
            self?.poolEvent(event)
        }
        try Task.checkCancellation()
        let size = io.gridSize
        let shell = try await connection.openShell(
            term: context.terminalType, cols: max(size.cols, 1), rows: max(size.rows, 1))
        guard !Task.isCancelled, !closed else {
            await shell.close()
            throw CancellationError()
        }
        if hadShell {
            reconnectCount += 1
            io.inject(SessionMessages.line(context.messages.reconnected(context.clock.now)))
        }
        hadShell = true
        shellGeneration = io.attach(shell)
        self.shell = shell
        connectedAt = context.clock.now
        reconnecting = false
        state = .connected
        afterConnect(connection: connection, shell: shell)
    }

    private func afterConnect(connection: any SSHConnection, shell: any SSHShell) {
        guard let hostID, let hosts = context.hosts, let key else { return }
        let detect = detectedOS == nil
        let pool = context.pool
        Task { [weak self, log] in
            do {
                let host = try await hosts.get(hostID)
                let command = host.startupCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                if !command.isEmpty {
                    let windows: Bool
                    if host.detectedOS.isEmpty {
                        windows = await pool.platform(for: key)?.platform.windows != nil
                    } else {
                        windows = Self.namesWindows(host.detectedOS)
                    }
                    try? await shell.write(Data((command + Self.lineEnd(windows: windows)).utf8))
                }
                _ = try await hosts.markConnected(hostID)
                if let self { self.onHostRecordChanged?(self) }
            } catch {
                log.logger.error("Recording the connection failed: \(String(describing: error), privacy: .public)")
            }
            guard detect else { return }
            let report = await pool.platform(for: key)
            if let os = report?.osName {
                self?.detectedOS = os
                self?.detectedOSID = report?.osID
                self?.detectedOSIDLike = report?.idLike
                if (try? await hosts.recordDetectedOS(os, for: hostID)) != nil, let self {
                    self.onHostRecordChanged?(self)
                }
            }
        }
    }

    /// True for an OS name that the platform probe gives a Windows host.
    static func namesWindows(_ os: String) -> Bool {
        os.hasPrefix("Windows")
    }

    /// The key that submits a typed line. A Unix pty turns CR into LF, but a Windows console
    /// reads LF as Ctrl+Enter, which PSReadLine and cmd.exe do not take as the end of a line.
    static func lineEnd(windows: Bool) -> String {
        windows ? "\r" : "\n"
    }

    private func poolEvent(_ event: PoolEvent) {
        switch event {
        case .progress(let progress, let prompt):
            guard state != .connected else { return }
            if let prompt {
                if let trusted = TrustedKey(prompt), trustedKeys.contains(trusted), let key {
                    context.pool.answer(.trust, to: prompt, key: key)
                    return
                }
                if !prompt.isHostKey { secretPromptSeen = true }
                state = .waitingForUser(prompt, progress)
            } else if reconnecting {
                state = .reconnecting(attempt: backoff.attempt, nextRetry: nil)
            } else {
                state = .connecting(progress)
            }
        case .lost(let error):
            guard state == .connected else { return }
            lost(error)
        }
    }

    private func lost(_ error: SSHError) {
        backoff.noteLoss(connectedSince: connectedAt, now: context.clock.now)
        // Leaves .connected at once: a dead shell invalidates the pool entry, which reports
        // the loss here as well, and both paths check for .connected.
        state = .reconnecting(attempt: backoff.attempt, nextRetry: nil)
        shellGeneration = nil
        shell = nil
        connectedAt = nil
        io.detach()
        io.inject(SessionMessages.line(context.messages.connectionLost(context.clock.now)))
        task?.cancel()
        task = Task { [weak self] in await self?.reconnectLoop(after: error) }
    }

    private func shellEnded(_ generation: Int) {
        guard generation == shellGeneration, state == .connected, let key else { return }
        guard let shell else {
            finishExited(status: 0, closesTab: io.receivedInput(in: generation))
            return
        }
        Task { [weak self] in
            let end = await Self.end(of: shell)
            guard let self else { return }
            guard self.shellGeneration == generation, self.state == .connected else { return }
            let typed = self.io.receivedInput(in: generation)
            let status: Int32
            switch end {
            case .exited(let reported):
                self.finishExited(status: reported, closesTab: typed)
                return
            case .terminated:
                guard await self.connectionAnswers(key, generation: generation) else { return }
                self.finishExited(status: 255, closesTab: false)
                return
            case .status(let local):
                status = local
            }
            if status == 255 || status < 0 {
                guard await self.connectionAnswers(key, generation: generation) else { return }
            }
            self.finishExited(status: status, closesTab: typed)
        }
    }

    /// True when the connection still answers after a shell ended. When it does not, the
    /// session is lost and reconnects; the caller stops. Also false when the shell was
    /// replaced or the session left `.connected` while the probe ran.
    private func connectionAnswers(_ key: RouteKey, generation: Int) async -> Bool {
        let alive = await probe(key)
        guard shellGeneration == generation, state == .connected else { return false }
        if !alive {
            context.pool.invalidate(key)
            if state == .connected { lost(.connectionLost) }
            return false
        }
        return true
    }

    private static func end(of shell: any SSHShell) async -> SSHShellEnd {
        await withTaskGroup(of: SSHShellEnd?.self) { group in
            group.addTask { await shell.waitForEnd() }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .status(-1)
        }
    }

    private func probe(_ key: RouteKey) async -> Bool {
        guard let connection = context.pool.connection(for: key) else { return false }
        let result = try? await connection.exec(ConnectionPool.livenessCommand, stdin: nil, timeout: 5)
        return result?.exitStatus == 0
    }

    /// The tab closes only when the user typed into this shell and it ended by itself: logout,
    /// `exit` and Ctrl+D all end with the status of the last command, so the status alone
    /// cannot tell them from a failure. Otherwise the card stays, because its text is the only
    /// explanation of a shell that ended on its own.
    private func finishExited(status: Int32, closesTab: Bool) {
        endShell()
        state = .disconnected(.exited(status: status))
        if closesTab { onFinished?(self) }
    }

    private func terminalClosed() {
        guard !closed else { return }
        close()
        onFinished?(self)
    }
}

extension Duration {
    var seconds: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}

/// A host key the user trusted: the hop and the exact fingerprint offered.
struct TrustedKey: Hashable {
    var endpoint: SSHEndpoint
    var fingerprint: String

    init?(_ prompt: SessionPrompt) {
        switch prompt {
        case .hostKeyUnknown(let hop, _, let fingerprint), .hostKeyChanged(let hop, _, _, let fingerprint):
            endpoint = hop.endpoint
            self.fingerprint = fingerprint
        default:
            return nil
        }
    }
}
