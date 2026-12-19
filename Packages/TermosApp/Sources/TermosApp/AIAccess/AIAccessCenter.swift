import Darwin
import Foundation
import Observation
import Synchronization
import TermosAI
import TermosSession
import TermosStore
import TermosTerminal

public enum AIServerFailure: Sendable, Equatable {
    /// Another process listens on the port.
    case portInUse(Int)
    case cannotListen(Int)
    /// The token could not be read from or saved to the Keychain.
    case tokenUnavailable
    /// The system did not allow the read. The token is still saved.
    case tokenAccessDenied
}

public enum AIServerState: Sendable, Equatable {
    case stopped
    case starting
    case running(port: Int)
    case failed(AIServerFailure)
}

/// The agent server and everything it drives: lifecycle, token, sessions, approvals and log.
///
/// The server runs only while AI access is on, listens on 127.0.0.1 only, and stops when the
/// app quits. Each start gets a fresh tool executor, so grants never survive a restart.
@MainActor
@Observable
public final class AIAccessCenter {
    public private(set) var serverState: AIServerState = .stopped
    public let activity = AIActivityLog()
    public let approvals: AIApprovalCenter
    public let sessions: AISessionRegistry

    @ObservationIgnored let defaults = AIPolicyDefaults()
    @ObservationIgnored let directory: AIStoreDirectory
    @ObservationIgnored let forwards: AIForwardService
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let library: Library
    @ObservationIgnored private let tokens: AITokenStore
    @ObservationIgnored private let token = AITokenCache()
    @ObservationIgnored private var server: TermosAIServer?
    /// Serializes starts and stops, so a stop always completes before the next start.
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private var observing = false
    @ObservationIgnored private let approvalTimeout: TimeInterval
    /// An approval card or a connection question needs the user.
    @ObservationIgnored public var onAttention: ((AIAttention) -> Void)?
    /// The window that gets the tab of a new agent session.
    @ObservationIgnored public var preferredWindow: (() -> UUID?)?

    init(
        settings: AppSettings, library: Library, sessionCenter: SessionCenter, hosts: any HostRepository,
        folders: any FolderRepository, forwardRepository: any ForwardRepository,
        tokens: AITokenStore, sleeper: any Sleeper, approvalTimeout: TimeInterval = 180
    ) {
        self.settings = settings
        self.library = library
        self.tokens = tokens
        self.approvalTimeout = approvalTimeout
        defaults.update(confirmation: settings.aiConfirmation, showsTabs: settings.aiShowsTabs)
        let recorder = AIActivityRecorder(log: activity)
        approvals = AIApprovalCenter(sleeper: sleeper, forwardTimeout: approvalTimeout)
        directory = AIStoreDirectory(
            hosts: hosts, folders: folders, forwards: forwardRepository, defaults: defaults,
            recorder: recorder, platforms: sessionCenter.engine.pool.platforms,
            approveDeletion: { [weak approvals] approval in await approvals?.approveHostDeletion(approval) ?? false },
            changed: { [weak library] in Task { await library?.reload() } })
        sessions = AISessionRegistry(
            engine: sessionCenter.engine, hosts: hosts, defaults: defaults, recorder: recorder
        ) { [weak sessionCenter, weak settings] host, feed in
            let appearance = settings.map {
                TerminalStyle.appearance(
                    settings: $0, host: host, isDark: sessionCenter?.isDark ?? false, systemAccent: sessionCenter?.systemAccent)
            } ?? TerminalAppearance()
            return TerminalSession(
                io: feed, appearance: appearance, policy: AIAccessCenter.watchPolicy,
                scrollbackLimit: settings?.scrollbackLines ?? 10_000)
        }
        forwards = AIForwardService(
            forwards: forwardRepository, hosts: hosts, engine: sessionCenter.forwards, approvals: approvals,
            defaults: defaults, recorder: recorder,
            changed: { [weak library] in Task { await library?.reload() } })
        sessionCenter.styledTerminals = { [weak sessions] in
            sessions?.sessions.map { ($0.hostID, $0.terminal) } ?? []
        }
        sessions.onRevokeHost = { [weak self] id in self?.revoke(hostID: id) }
        sessions.onSessionEnded = { [weak self] id in self?.revoke(sessionID: id) }
        sessions.onOpened = { [weak self] watch, showsTab in
            if showsTab { watch.windowID = self?.preferredWindow?() }
        }
        sessions.onPrompt = { [weak self] watch, _ in
            self?.onAttention?(.connection(sessionID: watch.id, hostID: watch.hostID, hostLabel: watch.hostLabel))
        }
        approvals.onPresent = { [weak self] card in
            self?.onAttention?(.approval(id: card.id, hostID: card.hostID, hostLabel: card.hostLabel))
        }
        approvals.onRejected = { [weak sessions] card in
            guard case .operation(let operation) = card.subject else { return }
            Task { await sessions?.recordRejected(operation, hostLabel: card.hostLabel, presentedAt: card.presentedAt) }
        }
    }

    /// A watch terminal only displays: it never answers the remote or writes the clipboard.
    static let watchPolicy: TerminalSecurityPolicy = {
        var policy = TerminalSecurityPolicy()
        policy.clipboardWrite = .deny
        return policy
    }()

    public var port: Int {
        if case .running(let port) = serverState { return port }
        return settings.aiPort
    }

    public var endpoint: String { "http://127.0.0.1:\(port)/mcp" }

    /// True while an agent command or transfer runs, or an agent request waits for the user.
    public var hasLiveWork: Bool {
        sessions.sessions.contains(where: \.isRunning) || !approvals.pending.isEmpty || !sessions.waitingSessions.isEmpty
    }

    /// Starts following the settings and the store, and the server when AI access is on.
    func start() async {
        observe()
        refresh()
        if settings.aiEnabled { await apply(enabled: true, port: settings.aiPort) }
    }

    /// Called when the switch or the port changes.
    public func configurationChanged(enabled: Bool, port: Int) async {
        await apply(enabled: enabled, port: port, revokingForwards: !enabled)
    }

    /// The current token. Shown only after the owner authenticated.
    public func currentToken() throws -> String {
        let value = try tokens.token()
        token.withLock { $0 = value }
        return value
    }

    /// Reads the token off the main thread, because the system may ask the user for access.
    public func loadToken() async throws -> String {
        let tokens = tokens
        let value = try await Task.detached { try tokens.token() }.value
        token.withLock { $0 = value }
        return value
    }

    /// Makes a new token. The server restarts, so every agent must use the new one and no
    /// grant of the old token survives.
    @discardableResult
    public func rotateToken() async throws -> String {
        let tokens = tokens
        let value = try await Task.detached { try tokens.regenerate() }.value
        token.withLock { $0 = value }
        if server != nil { await apply(enabled: true, port: port) }
        return value
    }

    /// Stops the server and closes every agent session, for quit.
    func shutdown() async {
        await apply(enabled: false, port: settings.aiPort)
    }

    /// Quit, a new token and a new port keep the forwards agents started; only switching AI
    /// access off revokes them.
    private func apply(enabled: Bool, port: Int, revokingForwards: Bool = false) async {
        let previous = transition
        let task = Task { @MainActor in
            await previous?.value
            await self.stopServer()
            if revokingForwards { self.forwards.revokeAll() }
            if enabled { await self.startServer(port: port) }
        }
        transition = task
        await task.value
    }

    private func stopServer() async {
        guard let server else {
            if case .failed = serverState {} else { serverState = .stopped }
            return
        }
        self.server = nil
        approvals.rejectAll()
        sessions.closeAll()
        await server.stop()
        serverState = .stopped
    }

    private func startServer(port: Int) async {
        serverState = .starting
        do {
            _ = try await loadToken()
        } catch StoreError.secretAccessDenied {
            serverState = .failed(.tokenAccessDenied)
            return
        } catch {
            serverState = .failed(.tokenUnavailable)
            return
        }
        guard let listenPort = UInt16(exactly: port), listenPort > 0 else {
            serverState = .failed(.cannotListen(port))
            return
        }
        let token = self.token
        let server = TermosAIServer(
            configuration: TermosAIServerConfiguration(
                port: listenPort,
                tokenProvider: { token.withLock { $0 } },
                executorConfiguration: AIToolExecutor.Configuration(approvalTimeout: approvalTimeout)),
            dependencies: AIToolDependencies(
                hosts: directory, groups: directory, forwards: forwards, sessions: sessions, transfers: sessions,
                approvals: approvals))
        do {
            let bound = try await server.start()
            self.server = server
            serverState = .running(port: Int(bound))
        } catch {
            await server.stop()
            serverState = .failed(Self.portIsTaken(port) ? .portInUse(port) : .cannotListen(port))
        }
    }

    private func revoke(hostID: UUID) {
        approvals.reject(hostID: hostID)
        guard let server else { return }
        Task { await server.revokeHost(hostID) }
    }

    private func revoke(sessionID: UUID) {
        approvals.reject(sessionID: sessionID)
        guard let server else { return }
        Task { await server.revokeSession(sessionID) }
    }

    private func refresh() {
        defaults.update(confirmation: settings.aiConfirmation, showsTabs: settings.aiShowsTabs)
        guard library.isLoaded else { return }
        sessions.refresh(hosts: library.hosts)
        forwards.refresh(hosts: library.hosts)
    }

    private func observe() {
        guard !observing else { return }
        observing = true
        track()
    }

    private func track() {
        withObservationTracking {
            _ = settings.aiConfirmation
            _ = settings.aiShowsTabs
            _ = library.hosts
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refresh()
                self.track()
            }
        }
    }

    /// True when a socket cannot bind the loopback port because it is in use.
    static func portIsTaken(_ port: Int) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(truncatingIfNeeded: port)).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result != 0 && errno == EADDRINUSE
    }
}

/// The token the server compares, readable from the server's threads.
final class AITokenCache: Sendable {
    private let value = Mutex("")

    func withLock<R: Sendable>(_ body: (inout String) -> R) -> R {
        value.withLock { body(&$0) }
    }
}

/// Something of AI access that needs the user.
public enum AIAttention: Sendable, Equatable {
    case approval(id: UUID, hostID: UUID, hostLabel: String)
    case connection(sessionID: UUID, hostID: UUID, hostLabel: String)
}
