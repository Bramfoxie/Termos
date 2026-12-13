import Foundation
import Observation
import TermosSSH
import TermosStore

/// Owns every live session and forward of the app. Windows share one engine.
@MainActor
@Observable
public final class SessionEngine {
    /// Open sessions in the order they were opened, across all windows.
    public private(set) var sessions: [Session] = []
    public let forwards: ForwardEngine
    public let transfers: TransferEngine
    @ObservationIgnored public let pool: ConnectionPool
    @ObservationIgnored private let context: SessionContext
    @ObservationIgnored private var events: (any SystemEventSource)?
    /// Asked on screen lock; true disconnects sessions and stops forwards until unlock.
    @ObservationIgnored public var disconnectsOnLock: () -> Bool = { false }
    /// Called when a session ended by itself: its shell exited with status 0, or its
    /// terminal closed the IO. The owner closes the tab.
    @ObservationIgnored public var onSessionFinished: ((Session) -> Void)?
    /// Called after a session stored its connection time or detected OS in the host record.
    @ObservationIgnored public var onHostRecordChanged: ((Session) -> Void)?
    @ObservationIgnored private var lockedForwards = false

    public init(
        transport: any SSHTransport,
        resolver: any RouteResolving,
        saver: (any SecretSaving)? = nil,
        hosts: (any HostRepository)? = nil,
        forwardRepository: (any ForwardRepository)? = nil,
        clock: any EngineClock = SystemEngineClock(),
        messages: SessionMessages = .english,
        sessionPolicy: ReconnectPolicy = .sessions,
        forwardPolicy: ReconnectPolicy = .forwards,
        transferPolicy: ReconnectPolicy = .transfers,
        terminalType: String = "xterm-256color"
    ) {
        let pool = ConnectionPool(transport: transport, resolver: resolver, saver: saver)
        self.pool = pool
        let context = SessionContext(
            pool: pool, resolver: resolver, hosts: hosts, forwards: forwardRepository, clock: clock,
            messages: messages, sessionPolicy: sessionPolicy, forwardPolicy: forwardPolicy,
            transferPolicy: transferPolicy, terminalType: terminalType)
        self.context = context
        forwards = ForwardEngine(context: context)
        transfers = TransferEngine(context: context)
    }

    /// The engine for a host app: OpenSSH with the given helper and state directory, routes
    /// and secrets from the store.
    public convenience init(
        stateDirectory: URL,
        askpassPath: String,
        hosts: any HostRepository,
        identities: any IdentityRepository,
        forwardRepository: any ForwardRepository,
        messages: SessionMessages
    ) {
        let configuration = OpenSSHConfiguration(
            stateDirectory: stateDirectory.path, askpassPath: askpassPath,
            systemAgentSocket: StoreRouteResolver.systemAgentSocket())
        self.init(
            transport: OpenSSHTransport(configuration: configuration),
            resolver: StoreRouteResolver(hosts: hosts, identities: identities),
            saver: StoreSecretSaver(identities: identities),
            hosts: hosts,
            forwardRepository: forwardRepository,
            messages: messages)
    }

    /// Opens a session and starts connecting.
    public func open(_ target: ConnectTarget) -> Session {
        let session = Session(target: target, context: context)
        session.onFinished = { [weak self] session in
            guard let self else { return }
            self.remove(session)
            self.onSessionFinished?(session)
        }
        session.onHostRecordChanged = { [weak self] session in self?.onHostRecordChanged?(session) }
        sessions.append(session)
        session.start()
        return session
    }

    public func session(_ id: UUID) -> Session? {
        sessions.first { $0.id == id }
    }

    /// Ends a session and forgets it.
    public func close(_ session: Session) {
        session.close()
        remove(session)
    }

    private func remove(_ session: Session) {
        sessions.removeAll { $0 === session }
    }

    /// Sessions that hold or seek a connection.
    public var liveSessions: [Session] { sessions.filter { $0.state.isLive } }

    /// True when quitting would end something the user may care about.
    public var hasLiveWork: Bool { !liveSessions.isEmpty || forwards.runningCount > 0 || transfers.activeCount > 0 }

    /// Starts following sleep, wake, network and screen lock.
    public func observe(_ source: any SystemEventSource) {
        events?.stop()
        events = source
        source.start { [weak self] event in self?.handle(event) }
    }

    public func handle(_ event: SystemEvent) {
        switch event {
        case .willSleep, .networkLost:
            break
        case .didWake, .networkChanged:
            Task {
                await pool.probeAll(timeout: 5)
                for session in sessions { session.retryNow() }
                forwards.retryNow()
                transfers.retryNow()
            }
        case .screenLocked:
            guard disconnectsOnLock() else { return }
            for session in sessions { session.disconnect(.screenLocked) }
            forwards.suspendAll()
            lockedForwards = true
        case .screenUnlocked:
            guard lockedForwards else { return }
            lockedForwards = false
            forwards.resumeSuspended()
        }
    }

    /// Closes every transfer, session, forward and connection, waiting at most `deadline`
    /// for transfers to remove their partial files and again for the SSH processes to end.
    public func shutdown(deadline: Duration) async {
        events?.stop()
        events = nil
        await transfers.shutdown(deadline: deadline)
        for session in sessions { session.close() }
        sessions.removeAll()
        forwards.stopAll()
        await pool.closeAll(deadline: deadline)
    }
}
