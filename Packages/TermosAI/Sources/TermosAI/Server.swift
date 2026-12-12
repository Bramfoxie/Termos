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
        self.maxConnections = maxConnections
        self.readTimeout = readTimeout
        self.idleTimeout = idleTimeout
        self.tokenProvider = tokenProvider
        self.executorConfiguration = executorConfiguration
    }
}

public final class TermosAIServer: @unchecked Sendable {
    private static let authFailureLimit = 8
    private static let authBaseDelay: TimeInterval = 0.005
    private static let authMaxDelay: TimeInterval = 0.2

    private final class Connection: @unchecked Sendable {
        enum Phase {
            case head
            case body(head: AIHTTPHead, length: Int)
        }

        let id = UUID()
        let nw: NWConnection
        var buffer = Data()
        var phase = Phase.head
        var authFailures = 0
        var closed = false
        var busy = false
        var generation = 0

        init(nw: NWConnection) {
            self.nw = nw
        }
    }

    private let configuration: TermosAIServerConfiguration
    private let dispatcher: AIRPCDispatcher
    private let queue = DispatchQueue(label: "com.termos.app.ai-server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [UUID: Connection] = [:]
    private var boundPort: UInt16?
    private var running = false

    public init(configuration: TermosAIServerConfiguration, dependencies: AIToolDependencies) {
        self.configuration = configuration
        self.dispatcher = AIRPCDispatcher(executor: AIToolExecutor(
            dependencies: dependencies, configuration: configuration.executorConfiguration))
    }

    public var actualPort: UInt16? {
        lock.withLock { boundPort }
    }

    public var isRunning: Bool {
        lock.withLock { running }
    }

    public var activeConnectionCount: Int {
        lock.withLock { connections.count }
    }

    public func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            let endpoint: NWEndpoint.Port = configuration.port == 0
                ? .any : (NWEndpoint.Port(rawValue: configuration.port) ?? .any)
            guard let listener = try? NWListener(using: parameters, on: endpoint) else { return }
            self.listener = listener
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.lock.withLock {
                        self.boundPort = listener.port?.rawValue
                        self.running = true
                    }
                case .failed, .cancelled:
                    self.lock.withLock {
                        self.running = false
                        self.boundPort = nil
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] nwConnection in
                self?.accept(nwConnection)
            }
            listener.start(queue: self.queue)
        }
    }

    public func stop() {
        queue.sync { [self] in
            listener?.cancel()
            listener = nil
            lock.withLock {
                running = false
                boundPort = nil
            }
            for connection in connections.values { close(connection) }
            connections.removeAll()
        }
    }

    private func accept(_ nw: NWConnection) {
        let admitted = lock.withLock { () -> Bool in
            guard connections.count < configuration.maxConnections else { return false }
            return true
        }
        guard admitted else {
            nw.cancel()
            return
        }
        let connection = Connection(nw: nw)
        lock.withLock { connections[connection.id] = connection }
        nw.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            if state == .cancelled || state == .failed(NWError.posix(.ECANCELED)) {
                self.queue.async { [weak self] in self?.forget(connection.id) }
            }
        }
        nw.start(queue: queue)
        armDeadline(connection, after: configuration.readTimeout)
        receive(connection)
    }

    private func forget(_ id: UUID) {
        if let connection = lock.withLock({ connections.removeValue(forKey: id) }) {
            connection.closed = true
            connection.generation += 1
        }
    }

    private func close(_ connection: Connection) {
        guard !connection.closed else { return }
        connection.closed = true
        connection.generation += 1
        connection.nw.cancel()
        _ = lock.withLock { connections.removeValue(forKey: connection.id) }
    }

    private func receive(_ connection: Connection) {
        connection.nw.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                connection.buffer.append(data)
                connection.generation += 1
            }
            if error != nil || complete, connection.buffer.isEmpty {
                self.close(connection)
                return
            }
            self.pump(connection)
            if !connection.closed {
                self.receive(connection)
            }
        }
    }

    private func pump(_ connection: Connection) {
        guard !connection.closed, !connection.busy else { return }
        switch connection.phase {
        case .head:
            switch AIHTTPParser.parseHead(from: connection.buffer) {
            case .needMore:
                armDeadline(connection, after: configuration.readTimeout)
                return
            case .failure(let status, let message):
                connection.busy = true
                send(connection, status: status, message: message, keepAlive: false)
            case .head(let head, let headerBytes):
                if head.method != "POST" {
                    connection.buffer.removeAll()
                    connection.busy = true
                    send(connection, status: 405, message: "Use POST",
                         extraHeaders: [("Allow", "POST")], keepAlive: false)
                    return
                }
                switch AIHTTPParser.bodyPlan(for: head) {
                case .reject(let status, let message):
                    connection.buffer.removeAll()
                    connection.busy = true
                    send(connection, status: status, message: message, keepAlive: false)
                case .length(let length):
                    connection.phase = .body(head: head, length: length)
                    connection.buffer.removeFirst(min(headerBytes, connection.buffer.count))
                    armDeadline(connection, after: configuration.readTimeout)
                    pump(connection)
                }
            }
        case .body(let head, let length):
            guard connection.buffer.count >= length else {
                armDeadline(connection, after: configuration.readTimeout)
                return
            }
            let body = connection.buffer.prefix(length)
            connection.buffer.removeFirst(length)
            connection.phase = .head
            connection.busy = true
            process(connection, head: head, body: Data(body))
        }
    }

    private func process(_ connection: Connection, head: AIHTTPHead, body: Data) {
        if head.path != "/mcp" {
            send(connection, status: 404, message: "Not found", keepAlive: false)
            return
        }
        if let origin = head.header("origin"), !AIRequestPolicy.isLoopbackOrigin(origin) {
            send(connection, status: 403, message: "Forbidden", keepAlive: true)
            return
        }
        if !AIRequestPolicy.acceptsJSON(head.header("accept")) {
            send(connection, status: 406, message: "Accept application/json", keepAlive: true)
            return
        }
        if let version = head.header("mcp-protocol-version"),
           !AIRPCDispatcher.supportedVersions.contains(version) {
            send(connection, status: 400, message: "Unsupported MCP-Protocol-Version", keepAlive: true)
            return
        }
        let presented: String = {
            let auth = head.header("authorization") ?? ""
            guard auth.hasPrefix("Bearer ") else { return "" }
            return String(auth.dropFirst(7))
        }()
        let token = configuration.tokenProvider()
        guard AIRequestPolicy.constantTimeEquals(presented, token) else {
            connection.authFailures += 1
            let failures = connection.authFailures
            if failures >= Self.authFailureLimit {
                send(connection, status: 401, message: "Unauthorized", keepAlive: false)
                return
            }
            let delay = min(Self.authBaseDelay * pow(2.0, Double(failures - 1)), Self.authMaxDelay)
            let id = connection.id
            let generation = connection.generation
            Task {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                self.queue.async { [weak self] in
                    guard let self, let current = self.lock.withLock({ self.connections[id] }),
                          current.generation == generation, !current.closed else { return }
                    self.send(current, status: 401, message: "Unauthorized", keepAlive: true)
                }
            }
            return
        }
        connection.authFailures = 0
        let id = connection.id
        let dispatcher = dispatcher
        Task {
            let (status, responseBody) = await dispatcher.handle(body: body)
            self.queue.async { [weak self] in
                guard let self, let current = self.lock.withLock({ self.connections[id] }),
                      !current.closed else { return }
                let keepAlive = AIHTTPParser.keepAlive(head: head, responseConnection: nil)
                self.sendJSON(current, status: status, body: responseBody, keepAlive: keepAlive)
            }
        }
    }

    private func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 406: return "Not Acceptable"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 431: return "Request Header Fields Too Large"
        default: return "Error"
        }
    }

    private func send(
        _ connection: Connection, status: Int, message: String,
        extraHeaders: [(String, String)] = [], keepAlive: Bool
    ) {
        let body = Data(message.utf8)
        let data = AIHTTPParser.response(
            status: status, reason: reason(for: status),
            headers: [("Content-Type", "text/plain; charset=utf-8")] + extraHeaders,
            body: body, version: "HTTP/1.1", keepAlive: keepAlive)
        transmit(connection, data: data, keepAlive: keepAlive)
    }

    private func sendJSON(_ connection: Connection, status: Int, body: Data?, keepAlive: Bool) {
        let data = AIHTTPParser.response(
            status: status, reason: reason(for: status),
            headers: [("Content-Type", "application/json")],
            body: body, version: "HTTP/1.1", keepAlive: keepAlive)
        transmit(connection, data: data, keepAlive: keepAlive)
    }

    private func transmit(_ connection: Connection, data: Data, keepAlive: Bool) {
        connection.nw.send(content: data, completion: .contentProcessed { [weak self, weak connection] _ in
            guard let self, let connection else { return }
            self.queue.async { [weak self, weak connection] in
                guard let self, let connection, !connection.closed else { return }
                connection.busy = false
                if keepAlive {
                    connection.generation += 1
                    self.armDeadline(connection, after: self.configuration.idleTimeout)
                    self.pump(connection)
                } else {
                    self.close(connection)
                }
            }
        })
    }

    private func armDeadline(_ connection: Connection, after interval: TimeInterval) {
        let id = connection.id
        let generation = connection.generation
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(interval, 0.05) * 1_000_000_000))
            self.queue.async { [weak self] in
                guard let self else { return }
                guard let current = self.lock.withLock({ self.connections[id] }),
                      !current.closed, !current.busy, current.generation == generation else { return }
                self.close(current)
            }
        }
    }
}
