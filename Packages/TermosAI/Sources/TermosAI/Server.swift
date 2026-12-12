import Foundation
import Network

public struct TermosAIServerConfiguration: Sendable {
    public var port: UInt16
    public var maxConnections: Int
    public var readTimeout: TimeInterval
    public var idleTimeout: TimeInterval
    public var tokenProvider: AITokenProvider
    public var executorConfiguration: AIToolExecutor.Configuration

    public static let defaultPort: UInt16 = 51837

    public init(
        port: UInt16 = TermosAIServerConfiguration.defaultPort,
        maxConnections: Int = 8,
        readTimeout: TimeInterval = 30,
        idleTimeout: TimeInterval = 120,
        tokenProvider: @escaping AITokenProvider,
        executorConfiguration: AIToolExecutor.Configuration = AIToolExecutor.Configuration()
    ) {
        self.port = port
        self.maxConnections = min(max(maxConnections, 1), 8)
        self.readTimeout = Self.timeout(readTimeout, fallback: 30)
        self.idleTimeout = Self.timeout(idleTimeout, fallback: 120)
        self.tokenProvider = tokenProvider
        self.executorConfiguration = executorConfiguration
    }

    private static func timeout(_ seconds: TimeInterval, fallback: TimeInterval) -> TimeInterval {
        seconds.isFinite && seconds > 0 ? min(seconds, 3600) : fallback
    }
}

public final class TermosAIServer: @unchecked Sendable {
    private final class Connection: @unchecked Sendable {
        let id = UUID()
        let socket: NWConnection
        var buffer = Data()
        var body: (length: Int, keepAlive: Bool)?
        var remoteEOF = false
        var closed = false
        var idle = false
        var timer: DispatchSourceTimer?

        init(_ socket: NWConnection) { self.socket = socket }
    }

    private let configuration: TermosAIServerConfiguration
    private let dispatcher: AIRPCDispatcher
    private let queue = DispatchQueue(label: "com.termos.app.ai-server")
    private let queueKey = DispatchSpecificKey<Bool>()
    private var listener: NWListener?
    private var connections: [UUID: Connection] = [:]
    private var work: [UUID: Task<Void, Never>] = [:]
    private var boundPort: UInt16?
    private var failures = 0
    private var lastFailure: ContinuousClock.Instant?

    public init(configuration: TermosAIServerConfiguration, dependencies: AIToolDependencies) {
        self.configuration = configuration
        self.dispatcher = AIRPCDispatcher(executor: AIToolExecutor(
            dependencies: dependencies, configuration: configuration.executorConfiguration))
        queue.setSpecific(key: queueKey, value: true)
    }

    public var actualPort: UInt16? { onQueue { boundPort } }
    public var isRunning: Bool { actualPort != nil }
    public var activeConnectionCount: Int { onQueue { connections.count } }

    private func onQueue<T>(_ operation: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return operation() }
        return queue.sync(execute: operation)
    }

    public func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            let parameters = NWParameters.tcp
            let port = NWEndpoint.Port(rawValue: configuration.port) ?? .any
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
            guard let listener = try? NWListener(using: parameters) else { return }
            self.listener = listener
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready: self.boundPort = listener.port?.rawValue
                case .failed, .cancelled: self.stop()
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] socket in
                guard let self, let listener, self.listener === listener else {
                    socket.cancel()
                    return
                }
                self.accept(socket)
            }
            listener.start(queue: queue)
        }
    }

    public func stop() {
        onQueue {
            listener?.cancel()
            listener = nil
            boundPort = nil
            for connection in Array(connections.values) { close(connection) }
            for task in work.values { task.cancel() }
        }
    }

    private func accept(_ socket: NWConnection) {
        guard connections.count < min(max(configuration.maxConnections, 1), 8) else {
            socket.cancel()
            return
        }
        let connection = Connection(socket)
        connections[connection.id] = connection
        socket.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled: self.close(connection)
            default: break
            }
        }
        socket.start(queue: queue)
        deadline(connection, seconds: configuration.readTimeout, fallback: 30)
        pump(connection)
    }

    private func close(_ connection: Connection) {
        guard !connection.closed else { return }
        connection.closed = true
        connection.timer?.cancel()
        connection.socket.cancel()
        connections.removeValue(forKey: connection.id)
        work[connection.id]?.cancel()
    }

    private func receive(_ connection: Connection, limit: Int) {
        guard !connection.remoteEOF else { close(connection); return }
        connection.socket.receive(minimumIncompleteLength: 1, maximumLength: limit) {
            [weak self, weak connection] data, _, complete, error in
            guard let self, let connection, !connection.closed else { return }
            guard error == nil else { self.close(connection); return }
            if let data, !data.isEmpty {
                if connection.idle {
                    connection.idle = false
                    self.deadline(connection, seconds: self.configuration.readTimeout, fallback: 30)
                }
                connection.buffer.append(data)
            }
            connection.remoteEOF = complete
            self.pump(connection)
        }
    }

    private func pump(_ connection: Connection) {
        guard !connection.closed else { return }
        if let body = connection.body {
            let remaining = body.length - connection.buffer.count
            if remaining > 0 {
                receive(connection, limit: min(remaining, 64 * 1024))
                return
            }
            let data = Data(connection.buffer.prefix(body.length))
            connection.buffer.removeFirst(body.length)
            connection.body = nil
            dispatch(connection, body: data, keepAlive: body.keepAlive)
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
        guard let boundPort, AIRequestPolicy.allowsHost(head.header("host"), port: boundPort) else {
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
        if let version = head.header("mcp-protocol-version"),
           !AIRPCDispatcher.supportedVersions.contains(version) {
            sendError(connection, status: 400, message: "Unsupported MCP-Protocol-Version")
            return
        }
        switch AIHTTPParser.bodyPlan(for: head) {
        case .reject(let status, let message):
            sendError(connection, status: status, message: message)
        case .length(let length):
            let presented = AIRequestPolicy.bearer(head.header("authorization"))
            let token = configuration.tokenProvider()
            guard !connection.closed else { return }
            guard AIRequestPolicy.constantTimeEquals(presented, token) else {
                rejectAuthentication(connection)
                return
            }
            connection.body = (length, AIHTTPParser.keepAlive(head: head, responseConnection: nil))
            pump(connection)
        }
    }

    private func rejectAuthentication(_ connection: Connection) {
        let now = ContinuousClock.now
        if let lastFailure, lastFailure.duration(to: now) > .seconds(10) { failures = 0 }
        lastFailure = now
        failures = min(failures + 1, 7)
        let delay = 5 * (1 << (failures - 1))
        connection.timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        connection.timer = timer
        timer.schedule(deadline: .now() + .milliseconds(min(delay, 200)))
        timer.setEventHandler { [weak self, weak connection] in
            guard let self, let connection, !connection.closed else { return }
            self.sendError(connection, status: 401, message: "Unauthorized",
                           headers: [("WWW-Authenticate", "Bearer")])
        }
        timer.resume()
    }

    private func dispatch(_ connection: Connection, body: Data, keepAlive: Bool) {
        guard work.count < 8 else {
            sendError(connection, status: 503, message: "Server busy")
            return
        }
        deadline(connection, seconds: 240, fallback: 240)
        let dispatcher = dispatcher
        let id = connection.id
        work[id] = Task { [weak self] in
            let (status, payload) = await dispatcher.handle(body: body)
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.work.removeValue(forKey: id)
                guard let connection = self.connections[id] else { return }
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
        let keepAlive = keepAlive && (!connection.remoteEOF || !connection.buffer.isEmpty)
        let reasons = [
            200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized",
            403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
            406: "Not Acceptable", 411: "Length Required", 413: "Content Too Large",
            431: "Request Header Fields Too Large", 503: "Service Unavailable",
        ]
        let data = AIHTTPParser.response(status: status, reason: reasons[status] ?? "Error",
                                         headers: headers, body: body, version: "HTTP/1.1", keepAlive: keepAlive)
        deadline(connection, seconds: configuration.readTimeout, fallback: 30)
        connection.socket.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection, !connection.closed else { return }
            guard keepAlive, error == nil else { self.close(connection); return }
            connection.idle = connection.buffer.isEmpty
            self.deadline(connection, seconds: connection.idle ? self.configuration.idleTimeout
                                                              : self.configuration.readTimeout,
                          fallback: connection.idle ? 120 : 30)
            self.pump(connection)
        })
    }

    private func deadline(_ connection: Connection, seconds: TimeInterval, fallback: TimeInterval) {
        let bounded = seconds.isFinite && seconds > 0 ? min(seconds, 3600) : fallback
        connection.timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        connection.timer = timer
        timer.schedule(deadline: .now() + .milliseconds(max(1, Int(bounded * 1000))))
        timer.setEventHandler { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.close(connection)
        }
        timer.resume()
    }
}
