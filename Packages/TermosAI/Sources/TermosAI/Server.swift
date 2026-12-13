import CryptoKit
import Foundation
import Network

public struct TermosAIServerConfiguration: Sendable {
    public let port: UInt16
    /// Sockets accepted at once, 1 to 8.
    public let maxConnections: Int
    /// Requests being served at once, 1 to 8. Work whose socket is gone counts until it ends.
    public let maxInFlight: Int
    /// Time from the first byte of a request to its last, and for a client to read a response.
    public let readTimeout: TimeInterval
    /// Time a keep-alive socket may stay silent between requests.
    public let idleTimeout: TimeInterval
    /// Time to flush one response to the peer.
    public let writeTimeout: TimeInterval
    /// Time one tool call may run before the request is abandoned.
    public let maxRequestDuration: TimeInterval
    public let tokenProvider: AITokenProvider
    public let executorConfiguration: AIToolExecutor.Configuration
    public let clock: any AIClock

    public static let defaultPort: UInt16 = 51837

    /// Out-of-range and non-finite values are replaced by the nearest valid value or the default.
    public init(
        port: UInt16 = TermosAIServerConfiguration.defaultPort,
        maxConnections: Int = 8,
        maxInFlight: Int = 8,
        readTimeout: TimeInterval = 30,
        idleTimeout: TimeInterval = 120,
        writeTimeout: TimeInterval = 30,
        maxRequestDuration: TimeInterval = 240,
        tokenProvider: @escaping AITokenProvider,
        executorConfiguration: AIToolExecutor.Configuration = AIToolExecutor.Configuration(),
        clock: any AIClock = AISystemClock()
    ) {
        self.port = port
        self.maxConnections = min(max(maxConnections, 1), 8)
        self.maxInFlight = min(max(maxInFlight, 1), 8)
        self.readTimeout = Self.timeout(readTimeout, fallback: 30)
        self.idleTimeout = Self.timeout(idleTimeout, fallback: 120)
        self.writeTimeout = Self.timeout(writeTimeout, fallback: 30)
        self.maxRequestDuration = Self.timeout(maxRequestDuration, fallback: 240)
        self.tokenProvider = tokenProvider
        self.executorConfiguration = executorConfiguration
        self.clock = clock
    }

    private static func timeout(_ seconds: TimeInterval, fallback: TimeInterval) -> TimeInterval {
        seconds.isFinite && seconds > 0 ? min(seconds, 3600) : fallback
    }
}

public enum TermosAIServerError: Error, Sendable {
    case cannotListen
    case stopped
}

/// Streamable HTTP transport for MCP, restricted to a JSON-only profile.
///
/// The server listens on 127.0.0.1 and answers POST /mcp with one JSON object per request.
/// - Accept must permit application/json, as MCP clients are required to send it. A request
///   without Accept gets 406.
/// - GET and DELETE on the endpoint get 405. There is no SSE stream, so a client of the 2024-11-05
///   HTTP+SSE transport cannot connect.
/// - JSON-RPC batches are rejected. Operation is stateless and no Mcp-Session-Id is issued.
/// - A request without MCP-Protocol-Version is treated as 2025-03-26. A listed version has no
///   effect on dispatch and an unlisted one gets 400.
/// - Cancel notifications are acknowledged and ignored.
/// - The request body is capped at 1 MiB. Inline text fits within that cap after JSON overhead,
///   and base64 carries at most about 768 KiB before JSON overhead. Larger files use local_path.
///
/// `start()` returns once the listener is ready. `stop()` returns after the listener is closed,
/// pending approvals are settled, work is cancelled and the AI sessions are disconnected. Call
/// `stop()` to completion before calling `start()` again. Each start uses a fresh tool executor,
/// so grants and pending approvals never survive a restart. Adapters must settle cancelled
/// work before the next generation can listen.
public final class TermosAIServer: @unchecked Sendable {
    private final class Connection: @unchecked Sendable {
        enum Phase { case idle, reading, delayingAuth, working, writing, lingering, closed }

        let id = UUID()
        let socket: NWConnection
        unowned let run: Run
        var buffer = Data()
        var phase = Phase.idle
        var plan: (length: Int, keepAlive: Bool, token: SHA256.Digest)?
        var remoteEOF = false
        var receiving = false
        var request: UUID?
        var lingerBudget = 0
        var timer: Task<Void, Never>?
        var timerToken = 0

        init(socket: NWConnection, run: Run) {
            self.socket = socket
            self.run = run
        }
    }

    private final class Run: @unchecked Sendable {
        let executor: AIToolExecutor
        let dispatcher: AIRPCDispatcher
        let listener: NWListener
        var port: UInt16?
        var connections: [UUID: Connection] = [:]
        var tasks: [UUID: Task<Void, Never>] = [:]
        var startWaiters: [CheckedContinuation<UInt16, any Error>] = []
        var cancelWaiters: [CheckedContinuation<Void, Never>] = []
        var listenerCancelled = false
        var stopped = false

        init(executor: AIToolExecutor, listener: NWListener) {
            self.executor = executor
            self.dispatcher = AIRPCDispatcher(executor: executor)
            self.listener = listener
        }
    }

    private let configuration: TermosAIServerConfiguration
    private let dependencies: AIToolDependencies
    private let queue = DispatchQueue(label: "com.termos.app.ai-server")
    private var run: Run?
    private var retirement: Task<Void, Never>?
    private var waitingStarts = 0
    private var failures = 0
    private var lastFailure: Duration?

    public init(configuration: TermosAIServerConfiguration, dependencies: AIToolDependencies) {
        self.configuration = configuration
        self.dependencies = dependencies
    }

    deinit {
        guard let run else { return }
        queue.async {
            Self.teardown(run)
            let tasks = Array(run.tasks.values)
            Task { await Self.release(run.executor, tasks: tasks) }
        }
    }

    var waitingStartCount: Int { get async { await onQueue { self.waitingStarts } } }

    var connectionCount: Int { get async { await onQueue { self.run?.connections.count ?? 0 } } }
    var inFlightCount: Int { get async { await onQueue { self.run?.tasks.count ?? 0 } } }
    public var isRunning: Bool { get async { await onQueue { self.run?.port != nil } } }
    var currentExecutor: AIToolExecutor? { get async { await onQueue { self.run?.executor } } }
    var bufferedByteCounts: [Int] {
        get async { await onQueue { self.run?.connections.values.map(\.buffer.count) ?? [] } }
    }

    var writingConnectionCount: Int {
        get async { await onQueue { self.run?.connections.values.filter { $0.phase == .writing }.count ?? 0 } }
    }

    var receivingConnectionCount: Int {
        get async { await onQueue { self.run?.connections.values.filter(\.receiving).count ?? 0 } }
    }

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    /// Starts listening and returns the bound port. Starting a running server returns its port.
    @discardableResult
    public func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { self.begin(continuation) }
        }
    }

    /// Stops admitting requests and tears the current run down. Safe to call when not running.
    public func stop() async {
        let teardown = await onQueue {
            if let run = self.run { self.retire(run) }
            return self.retirement
        }
        await teardown?.value
    }

    /// Settles the host's pending approvals and ends its session grants.
    public func revokeHost(_ id: UUID) async {
        let executor = await onQueue { self.run?.executor }
        await executor?.revoke(hostID: id)
    }

    public func revokeSession(_ id: UUID) async {
        let executor = await onQueue { self.run?.executor }
        await executor?.revoke(sessionID: id)
    }

    private static func release(_ executor: AIToolExecutor, tasks: [Task<Void, Never>]) async {
        await executor.shutdown()
        for task in tasks { await task.value }
        await executor.dependencies.sessions.disconnectOwned(by: executor.sessionOwner)
    }

    private func retire(_ run: Run, startError: TermosAIServerError = .stopped) {
        self.run = nil
        Self.teardown(run, startError: startError)
        let tasks = Array(run.tasks.values)
        let queue = self.queue
        retirement = Task { [weak self] in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                queue.async {
                    if run.listenerCancelled { continuation.resume() }
                    else { run.cancelWaiters.append(continuation) }
                }
            }
            await Self.release(run.executor, tasks: tasks)
            await self?.onQueue { [weak self] in self?.retirement = nil }
        }
    }

    private func begin(_ continuation: CheckedContinuation<UInt16, any Error>) {
        if let retirement {
            waitingStarts += 1
            Task {
                await retirement.value
                queue.async {
                    self.waitingStarts -= 1
                    self.begin(continuation)
                }
            }
            return
        }
        if let run {
            if let port = run.port { continuation.resume(returning: port) } else { run.startWaiters.append(continuation) }
            return
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let port = NWEndpoint.Port(rawValue: configuration.port) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            continuation.resume(throwing: TermosAIServerError.cannotListen)
            return
        }
        let run = Run(
            executor: AIToolExecutor(
                dependencies: dependencies, configuration: configuration.executorConfiguration,
                clock: configuration.clock),
            listener: listener)
        self.run = run
        run.startWaiters.append(continuation)
        listener.stateUpdateHandler = { [weak self, weak run] state in
            guard let run else { return }
            if case .cancelled = state {
                run.listenerCancelled = true
                run.listener.stateUpdateHandler = nil
                let waiters = run.cancelWaiters
                run.cancelWaiters = []
                waiters.forEach { $0.resume() }
            } else {
                self?.listenerChanged(run, state)
            }
        }
        listener.newConnectionHandler = { [weak self, weak run] socket in
            guard let self, let run else { socket.cancel(); return }
            self.accept(run, socket)
        }
        listener.start(queue: queue)
    }

    private func listenerChanged(_ run: Run, _ state: NWListener.State) {
        switch state {
        case .ready:
            guard self.run === run, run.port == nil else { return }
            guard let port = run.listener.port?.rawValue else {
                failListener(run)
                return
            }
            run.port = port
            let waiters = run.startWaiters
            run.startWaiters = []
            waiters.forEach { $0.resume(returning: port) }
        case .failed:
            failListener(run)
        default:
            break
        }
    }

    private func failListener(_ run: Run) {
        guard self.run === run else { return }
        retire(run, startError: .cannotListen)
    }

    private static func teardown(_ run: Run, startError: TermosAIServerError = .stopped) {
        run.stopped = true
        run.listener.newConnectionHandler = nil
        run.listener.cancel()
        for connection in Array(run.connections.values) { close(connection) }
        for task in run.tasks.values { task.cancel() }
        let waiters = run.startWaiters
        run.startWaiters = []
        waiters.forEach { $0.resume(throwing: startError) }
    }

    private func accept(_ run: Run, _ socket: NWConnection) {
        guard self.run === run, !run.stopped, run.connections.count < configuration.maxConnections else {
            socket.cancel()
            return
        }
        let connection = Connection(socket: socket, run: run)
        run.connections[connection.id] = connection
        socket.stateUpdateHandler = { [weak run, weak connection] state in
            guard let run, let connection, run.connections[connection.id] === connection else { return }
            switch state {
            case .failed, .cancelled: Self.close(connection)
            default: break
            }
        }
        socket.start(queue: queue)
        arm(connection, configuration.readTimeout) { _, connection in Self.close(connection) }
        receive(connection, limit: AIHTTPParser.maxHeaderBytes + 4)
    }

    private static func close(_ connection: Connection) {
        guard connection.phase != .closed else { return }
        connection.phase = .closed
        connection.timer?.cancel()
        connection.timer = nil
        connection.socket.stateUpdateHandler = nil
        connection.socket.cancel()
        connection.run.connections.removeValue(forKey: connection.id)
        if let request = connection.request { connection.run.tasks[request]?.cancel() }
    }

    /// One timer per connection. Arming replaces the previous one.
    private func arm(
        _ connection: Connection, _ seconds: TimeInterval,
        _ expired: @escaping @Sendable (TermosAIServer, Connection) -> Void
    ) {
        connection.timer?.cancel()
        connection.timerToken &+= 1
        let token = connection.timerToken
        let clock = configuration.clock
        let duration = Duration.milliseconds(max(1, Int((seconds * 1000).rounded(.up))))
        let deadline = clock.monotonicTime() + duration
        connection.timer = Task { [weak self, weak connection] in
            do { try await clock.sleep(until: deadline) } catch { return }
            self?.queue.async { [weak self, weak connection] in
                guard let self, let connection, connection.phase != .closed,
                      connection.timerToken == token else { return }
                expired(self, connection)
            }
        }
    }

    private func receive(_ connection: Connection, limit: Int) {
        guard connection.phase == .idle || connection.phase == .reading else { return }
        guard !connection.remoteEOF, limit > 0 else { Self.close(connection); return }
        connection.receiving = true
        connection.socket.receive(minimumIncompleteLength: 1, maximumLength: limit) {
            [weak self, weak connection] data, _, complete, error in
            guard let self, let connection,
                  connection.phase == .idle || connection.phase == .reading else { return }
            connection.receiving = false
            guard error == nil else { Self.close(connection); return }
            if let data, !data.isEmpty {
                if connection.phase == .idle {
                    connection.phase = .reading
                    self.arm(connection, self.configuration.readTimeout) { $0.requestTimedOut($1) }
                }
                connection.buffer.append(data)
            }
            connection.remoteEOF = complete
            self.pump(connection)
        }
    }

    private func requestTimedOut(_ connection: Connection) {
        guard connection.phase == .reading else { Self.close(connection); return }
        sendError(connection, status: 408, message: "Request timeout")
    }

    private func pump(_ connection: Connection) {
        guard connection.phase == .idle || connection.phase == .reading else { return }
        if let plan = connection.plan {
            let remaining = plan.length - connection.buffer.count
            if remaining > 0 {
                receive(connection, limit: min(remaining, 64 * 1024))
                return
            }
            let body = Data(connection.buffer.prefix(plan.length))
            connection.buffer.removeFirst(plan.length)
            connection.plan = nil
            let current = configuration.tokenProvider()
            guard !current.isEmpty,
                  AIRequestPolicy.constantTimeEquals(plan.token, AIRequestPolicy.tokenDigest(current)) else {
                rejectAuthentication(connection)
                return
            }
            dispatch(connection, body: body, keepAlive: plan.keepAlive)
            return
        }
        switch AIHTTPParser.parseHead(from: connection.buffer) {
        case .needMore:
            receive(connection, limit: AIHTTPParser.maxHeaderBytes + 4 - connection.buffer.count)
        case .failure(let status, let message):
            sendError(connection, status: status, message: message)
        case .head(let head, let bytes):
            connection.buffer.removeFirst(bytes)
            checkHead(connection, head: head)
        }
    }

    private func checkHead(_ connection: Connection, head: AIHTTPHead) {
        guard let port = connection.run.port, AIRequestPolicy.allowsHost(head.header("host"), port: port) else {
            sendError(connection, status: 400, message: "Invalid Host")
            return
        }
        if let origin = head.header("origin"), !AIRequestPolicy.isLoopbackOrigin(origin) {
            sendError(connection, status: 403, message: "Forbidden")
            return
        }
        guard head.path == "/mcp" else {
            sendError(connection, status: 404, message: "Not found")
            return
        }
        guard head.method == "POST" else {
            sendError(connection, status: 405, message: "Use POST", headers: [("Allow", "POST")])
            return
        }
        guard AIRequestPolicy.acceptsJSON(head.header("accept")) else {
            sendError(connection, status: 406, message: "Accept application/json")
            return
        }
        let version = head.header("mcp-protocol-version") ?? AIRPCDispatcher.defaultVersion
        if !AIRPCDispatcher.supportedVersions.contains(version) {
            sendError(connection, status: 400, message: "Unsupported MCP-Protocol-Version")
            return
        }
        switch AIHTTPParser.bodyPlan(for: head) {
        case .reject(let status, let message):
            sendError(connection, status: status, message: message)
        case .length(let length):
            let presented = AIRequestPolicy.bearer(head.header("authorization"))
            let token = configuration.tokenProvider()
            guard AIRequestPolicy.constantTimeEquals(presented, token) else {
                rejectAuthentication(connection)
                return
            }
            connection.plan = (
                length, AIHTTPParser.keepAlive(head: head, responseConnection: nil),
                AIRequestPolicy.tokenDigest(token))
            pump(connection)
        }
    }

    /// The delay grows with failures from all sockets together, so reconnecting does not reset it.
    private func rejectAuthentication(_ connection: Connection) {
        let now = configuration.clock.monotonicTime()
        if let lastFailure, now - lastFailure > .seconds(10) { failures = 0 }
        lastFailure = now
        failures = min(failures + 1, 7)
        let delay = min(5 * (1 << (failures - 1)), 200)
        connection.phase = .delayingAuth
        arm(connection, Double(delay) / 1000) { server, connection in
            server.sendError(connection, status: 401, message: "Unauthorized",
                             headers: [("WWW-Authenticate", "Bearer")])
        }
    }

    private func dispatch(_ connection: Connection, body: Data, keepAlive: Bool) {
        let run = connection.run
        guard run.tasks.count < configuration.maxInFlight else {
            sendError(connection, status: 503, message: "Server busy")
            return
        }
        connection.phase = .working
        let lifetime = AIRequestLifetime()
        arm(connection, configuration.maxRequestDuration) { server, connection in
            guard lifetime.abandon() else { return }
            if let request = connection.request { connection.run.tasks[request]?.cancel() }
            server.sendError(connection, status: 503, message: "Request timed out")
        }
        let request = UUID()
        let connectionID = connection.id
        connection.request = request
        let dispatcher = run.dispatcher
        run.tasks[request] = Task { [weak self, weak run] in
            let (status, payload) = await AIRequestLifetime.$current.withValue(lifetime) {
                await dispatcher.handle(body: body)
            }
            self?.queue.async { [weak self, weak run] in
                guard let self, let run else { return }
                run.tasks.removeValue(forKey: request)
                guard !run.stopped, let connection = run.connections[connectionID],
                      connection.phase == .working, connection.request == request else { return }
                self.send(connection, status: status, body: payload,
                          headers: [("Content-Type", "application/json")], keepAlive: keepAlive)
            }
        }
    }

    private func sendError(
        _ connection: Connection, status: Int, message: String, headers: [(String, String)] = []
    ) {
        send(connection, status: status, body: Data(message.utf8),
             headers: [("Content-Type", "text/plain; charset=utf-8")] + headers, keepAlive: false)
    }

    private func send(
        _ connection: Connection, status: Int, body: Data?,
        headers: [(String, String)], keepAlive: Bool
    ) {
        guard connection.phase != .closed else { return }
        let keepAlive = keepAlive && (!connection.remoteEOF || !connection.buffer.isEmpty)
        let reasons = [
            200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized",
            403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
            406: "Not Acceptable", 408: "Request Timeout", 411: "Length Required",
            413: "Content Too Large", 431: "Request Header Fields Too Large",
            503: "Service Unavailable",
        ]
        let data = AIHTTPParser.response(status: status, reason: reasons[status] ?? "Error",
                                         headers: headers, body: body, version: "HTTP/1.1", keepAlive: keepAlive)
        connection.phase = .writing
        arm(connection, configuration.writeTimeout) { _, connection in Self.close(connection) }
        connection.socket.send(
            content: data, contentContext: keepAlive ? .defaultMessage : .finalMessage, isComplete: true,
            completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection, connection.phase == .writing else { return }
            guard error == nil else { Self.close(connection); return }
            guard keepAlive else { self.linger(connection); return }
            connection.request = nil
            if connection.buffer.isEmpty {
                connection.phase = .idle
                self.arm(connection, self.configuration.idleTimeout) { _, connection in Self.close(connection) }
            } else {
                connection.phase = .reading
                self.arm(connection, self.configuration.readTimeout) { $0.requestTimedOut($1) }
            }
            self.pump(connection)
        })
    }

    /// After a final response the write side is already shut. Unread request bytes are discarded
    /// until the peer closes, because closing a socket that holds unread data resets the
    /// connection and can destroy the response before the client reads it.
    private func linger(_ connection: Connection) {
        connection.phase = .lingering
        connection.lingerBudget = AIHTTPParser.maxBodyBytes + AIHTTPParser.maxHeaderBytes + 4
        arm(connection, min(configuration.readTimeout, 5)) { _, connection in Self.close(connection) }
        drain(connection)
    }

    private func drain(_ connection: Connection) {
        connection.socket.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self, weak connection] data, _, complete, error in
            guard let self, let connection, connection.phase == .lingering else { return }
            connection.lingerBudget -= data?.count ?? 0
            guard error == nil, !complete, connection.lingerBudget > 0 else { Self.close(connection); return }
            self.drain(connection)
        }
    }
}
