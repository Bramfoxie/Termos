import Darwin
import Dispatch
import Foundation
import TermosRouteCore

public enum HelperConnectionError: Error, Equatable, Sendable {
    case closed
    case timedOut
    case badAnswer
}

public enum AddOutcome: Sendable, Equatable {
    /// Added; the interface the table now shows for it.
    case added(interface: String?)
    /// A route that Termos did not add is in the way; its target, and whether Replace may take its place.
    case conflict(RouteTarget?, replaceable: Bool)
    case failed(code: HelperErrorCode, detail: String?)
}

/// The app side of the channel to a running helper.
public protocol RouteHelperConnecting: AnyObject, Sendable {
    func add(_ network: IPNetwork, target: RouteTarget, replace: Bool) async throws(HelperConnectionError) -> AddOutcome
    /// Returns false when the delete failed; the helper then keeps the route and deletes it at withdrawal.
    @discardableResult
    func remove(_ network: IPNetwork) async throws(HelperConnectionError) -> Bool
    func list() async throws(HelperConnectionError) -> [HelperRoute]
    /// Called once, on any queue, when the channel closes for any reason.
    func onClose(_ handler: @escaping @Sendable () -> Void)
}

/// Speaks the helper protocol over a socket. Requests run one at a time; the helper answers
/// each within `timeout` or the channel is closed, which makes the helper withdraw its routes.
public final class HelperConnection: RouteHelperConnecting, @unchecked Sendable {
    public static let timeout: DispatchTimeInterval = .seconds(20)

    private let queue = DispatchQueue(label: "com.termos.app.routes.helper")
    private let descriptor: Int32
    /// The process ID the helper reported in its greeting.
    public let helperPID: pid_t
    private var source: DispatchSourceRead?
    private var buffer = LineBuffer()
    private var isClosed = false
    private var closeHandlers: [@Sendable () -> Void] = []
    private var sequence = 0
    private var pending: Pending?
    /// Requests wait here so only one is on the wire at a time.
    private var waiting: [() -> Void] = []

    private struct Pending {
        let seq: Int
        var responses: [HelperResponse]
        let continuation: CheckedContinuation<[HelperResponse], any Error>
    }

    /// Takes ownership of `descriptor` and waits for the helper's greeting.
    public static func open(descriptor: Int32, timeout: Duration = .seconds(15)) async throws(HelperConnectionError) -> HelperConnection {
        let greeting: (pid: pid_t, rest: [UInt8])
        do {
            greeting = try await Task.detached { try Self.readGreeting(descriptor, timeout: timeout) }.value
        } catch {
            Darwin.close(descriptor)
            throw (error as? HelperConnectionError) ?? .badAnswer
        }
        let connection = HelperConnection(descriptor: descriptor, pid: greeting.pid)
        connection.start(leftover: greeting.rest)
        return connection
    }

    private init(descriptor: Int32, pid: pid_t) {
        self.descriptor = descriptor
        self.helperPID = pid
    }

    /// Dropping the last reference closes the channel, so the helper withdraws its routes.
    deinit {
        source?.cancel()
        if !isClosed {
            Darwin.close(descriptor)
            Self.reap(helperPID)
        }
    }

    public func add(_ network: IPNetwork, target: RouteTarget, replace: Bool) async throws(HelperConnectionError) -> AddOutcome {
        try Self.addOutcome(try await send { .add(seq: $0, network: network, target: target, replace: replace) })
    }

    @discardableResult
    public func remove(_ network: IPNetwork) async throws(HelperConnectionError) -> Bool {
        try Self.removed(try await send { .remove(seq: $0, network: network) })
    }

    public func list() async throws(HelperConnectionError) -> [HelperRoute] {
        try Self.routes(try await send { .list(seq: $0) })
    }

    static func addOutcome(_ responses: [HelperResponse]) throws(HelperConnectionError) -> AddOutcome {
        switch responses.last {
        case .ok(_, let detail): return .added(interface: detail)
        case .error(_, .conflict, let detail): return .conflict(detail.flatMap(RouteTarget.init), replaceable: true)
        case .error(_, .conflictLocked, let detail): return .conflict(detail.flatMap(RouteTarget.init), replaceable: false)
        case .error(_, let code, let detail): return .failed(code: code, detail: detail)
        default: throw .badAnswer
        }
    }

    static func removed(_ responses: [HelperResponse]) throws(HelperConnectionError) -> Bool {
        switch responses.last {
        case .ok: return true
        case .error(_, .system, _): return false
        default: throw .badAnswer
        }
    }

    static func routes(_ responses: [HelperResponse]) throws(HelperConnectionError) -> [HelperRoute] {
        guard case .ok = responses.last else { throw .badAnswer }
        return responses.compactMap {
            if case .route(_, let network, let target, let displaced, let present) = $0 {
                return HelperRoute(network: network, target: target, displaced: displaced, isPresent: present)
            }
            return nil
        }
    }

    public func ping() async throws(HelperConnectionError) {
        let responses = try await send { .ping(seq: $0) }
        guard case .ok = responses.last else { throw .badAnswer }
    }

    public func onClose(_ handler: @escaping @Sendable () -> Void) {
        queue.async {
            if self.isClosed { handler() } else { self.closeHandlers.append(handler) }
        }
    }

    /// Closes the channel; the helper then withdraws every route and exits.
    public func close() {
        queue.async { self.shutDown() }
    }

    private func send(_ make: @escaping @Sendable (Int) -> HelperRequest) async throws(HelperConnectionError) -> [HelperResponse] {
        do {
            return try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    let begin = { self.begin(make, continuation) }
                    if self.pending == nil && self.waiting.isEmpty { begin() } else { self.waiting.append(begin) }
                }
            }
        } catch {
            throw (error as? HelperConnectionError) ?? .closed
        }
    }

    private func begin(_ make: (Int) -> HelperRequest, _ continuation: CheckedContinuation<[HelperResponse], any Error>) {
        guard !isClosed else {
            continuation.resume(throwing: HelperConnectionError.closed)
            return
        }
        sequence += 1
        let seq = sequence
        let line = Array((make(seq).line + "\n").utf8)
        pending = Pending(seq: seq, responses: [], continuation: continuation)
        guard writeAll(line) else {
            shutDown()
            return
        }
        queue.asyncAfter(deadline: .now() + Self.timeout) {
            guard self.pending?.seq == seq else { return }
            self.finish(throwing: .timedOut)
            self.shutDown()
        }
    }

    private func start(leftover: [UInt8]) {
        queue.async { [weak self] in
            guard let self else { return }
            if !leftover.isEmpty { self.receive(leftover) }
            let source = DispatchSource.makeReadSource(fileDescriptor: self.descriptor, queue: self.queue)
            source.setEventHandler { [weak self] in self?.readAvailable() }
            self.source = source
            source.resume()
        }
    }

    private func readAvailable() {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let length = read(descriptor, &bytes, bytes.count)
        if length < 0, errno == EINTR || errno == EAGAIN { return }
        guard length > 0 else {
            shutDown()
            return
        }
        receive(bytes[0..<length])
    }

    private func receive(_ bytes: some Collection<UInt8>) {
        guard case .success(let lines) = buffer.append(bytes) else {
            shutDown()
            return
        }
        for line in lines {
            guard let response = HelperResponse.parse(line), var current = pending else {
                shutDown()
                return
            }
            let seq: Int
            let final: Bool
            switch response {
            case .ok(let value, _), .error(let value, _, _): seq = value; final = true
            case .route(let value, _, _, _, _): seq = value; final = false
            case .hello: shutDown(); return
            }
            guard seq == current.seq else {
                shutDown()
                return
            }
            current.responses.append(response)
            pending = current
            if final {
                pending = nil
                current.continuation.resume(returning: current.responses)
                if !waiting.isEmpty { waiting.removeFirst()() }
            }
        }
    }

    private func finish(throwing error: HelperConnectionError) {
        if let current = pending {
            pending = nil
            current.continuation.resume(throwing: error)
        }
    }

    private func shutDown() {
        guard !isClosed else { return }
        isClosed = true
        finish(throwing: .closed)
        let queued = waiting
        waiting.removeAll()
        queued.forEach { $0() }
        source?.cancel()
        source = nil
        Darwin.close(descriptor)
        Self.reap(helperPID)
        let handlers = closeHandlers
        closeHandlers.removeAll()
        handlers.forEach { $0() }
    }

    /// The helper is a child of the app; collect its exit status once it has withdrawn its
    /// routes and exited, so it does not stay a zombie.
    private static func reap(_ pid: pid_t) {
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        }
    }

    private func writeAll(_ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { raw in
                write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += written
        }
        return true
    }

    private static func readGreeting(_ descriptor: Int32, timeout: Duration) throws -> (pid: pid_t, rest: [UInt8]) {
        var collected: [UInt8] = []
        var bytes = [UInt8](repeating: 0, count: 512)
        let deadline = ContinuousClock.now + timeout
        while true {
            let remaining = deadline - ContinuousClock.now
            let milliseconds = Int32(max(0, remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000))
            guard milliseconds > 0 else { throw HelperConnectionError.timedOut }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, milliseconds)
            if ready < 0 && errno == EINTR { continue }
            guard ready == 1 else { throw HelperConnectionError.timedOut }
            let length = read(descriptor, &bytes, bytes.count)
            guard length > 0 else { throw HelperConnectionError.closed }
            collected += bytes[0..<length]
            guard collected.count <= HelperProtocol.maxLineLength * 2 else { throw HelperConnectionError.badAnswer }
            if let end = collected.firstIndex(of: 0x0a) {
                let line = String(decoding: collected[..<end], as: UTF8.self)
                guard case .hello(let version, let pid) = HelperResponse.parse(line), version == HelperProtocol.version else {
                    throw HelperConnectionError.badAnswer
                }
                return (pid, Array(collected[(end + 1)...]))
            }
        }
    }
}
