import Darwin
import Foundation
import Synchronization

/// A blocking TCP client that reports why a read returned: a response, end of stream, a reset or
/// a timeout. URLSession and Network.framework hide those differences.
final class RawClient: @unchecked Sendable {
    struct Response {
        var status: Int
        var headers: [String: String]
        var body: Data
        var text: String { String(decoding: body, as: UTF8.self) }
    }

    enum Read {
        case response(Response)
        case eof
        case reset
        case failure(Int32)
        case timeout
    }

    enum Ended: Equatable {
        case eof
        case reset
        case failure(Int32)
        case timeout
        case data
    }

    let fd: Int32
    let port: UInt16
    private var buffer = Data()
    private let open = Mutex(true)

    /// Connects over IPv4 loopback unless another family or address is given.
    init(port: UInt16, host: String = "127.0.0.1", family: Int32 = AF_INET, receiveBuffer: Int32? = nil) throws {
        self.port = port
        let candidate = socket(family, SOCK_STREAM, 0)
        guard candidate >= 0 else { throw NSError(domain: "RawClient", code: 1) }
        var yes: Int32 = 1
        setsockopt(candidate, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        if var receiveBuffer {
            setsockopt(candidate, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size))
        }
        let connected: Int32
        if family == AF_INET6 {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            inet_pton(AF_INET6, host, &address.sin6_addr)
            connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(candidate, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            inet_pton(AF_INET, host, &address.sin_addr)
            connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(candidate, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard connected == 0 else {
            Darwin.close(candidate)
            throw NSError(domain: "RawClient", code: Int(errno))
        }
        fd = candidate
    }

    deinit { close() }

    /// Closes the descriptor once; later calls do nothing.
    func close() {
        if open.withLock({ state -> Bool in defer { state = false }; return state }) { Darwin.close(fd) }
    }

    /// Closes with a reset instead of an orderly shutdown.
    func abort() {
        var linger = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<linger>.size))
        close()
    }

    func shutdownWrite() { Darwin.shutdown(fd, SHUT_WR) }

    func send(_ text: String) { send(Data(text.utf8)) }

    func send(_ data: Data) {
        var offset = 0
        data.withUnsafeBytes { raw in
            while offset < raw.count {
                let sent = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                if sent <= 0 { return }
                offset += sent
            }
        }
    }

    /// Writes until the kernel refuses more and returns how many bytes it took.
    func sendWhatFits(_ data: Data) -> Int {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        defer { _ = fcntl(fd, F_SETFL, flags) }
        var offset = 0
        data.withUnsafeBytes { raw in
            while offset < raw.count {
                let sent = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                if sent <= 0 { return }
                offset += sent
            }
        }
        return offset
    }

    /// Reads block in poll, so they run on a dispatch thread and never occupy the cooperative pool
    /// that the server under test needs.
    private func offload<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: work()) }
        }
    }

    func readResponse(timeoutMilliseconds: Int32 = 5000) async -> Read {
        await offload { self.blockingReadResponse(timeoutMilliseconds) }
    }

    /// Discards what arrives until the stream ends, resets or goes quiet.
    func readToEnd(timeoutMilliseconds: Int32 = 5000) async -> Ended {
        await offload { self.blockingReadToEnd(timeoutMilliseconds) }
    }

    /// Waits for the peer to close. Unread bytes count as data.
    func readUntilClosed(timeoutMilliseconds: Int32 = 5000) async -> Ended {
        await offload { self.blockingReadUntilClosed(timeoutMilliseconds) }
    }

    private enum Fill {
        case data
        case eof
        case reset
        case failure(Int32)
        case timeout
    }

    private func fill(timeout: Int32) -> Fill {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, timeout)
        if ready == 0 { return .timeout }
        if ready < 0 { return .failure(errno) }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let count = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        if count > 0 {
            buffer.append(contentsOf: chunk.prefix(count))
            return .data
        }
        if count == 0 { return .eof }
        return errno == ECONNRESET ? .reset : .failure(errno)
    }

    private static func milliseconds(until deadline: ContinuousClock.Instant) -> Int32? {
        let duration = ContinuousClock.now.duration(to: deadline)
        guard duration > .zero else { return nil }
        let parts = duration.components
        return max(1, Int32(clamping: parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000))
    }

    private func blockingReadResponse(_ timeoutMilliseconds: Int32) -> Read {
        let terminator = Data("\r\n\r\n".utf8)
        let deadline = ContinuousClock.now + .milliseconds(timeoutMilliseconds)
        while true {
            if let range = buffer.range(of: terminator),
               let head = String(data: buffer.prefix(upTo: range.lowerBound), encoding: .utf8) {
                let lines = head.components(separatedBy: "\r\n")
                let status = Int(lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? "") ?? -1
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                        .trimmingCharacters(in: .whitespaces)
                }
                let length = Int(headers["content-length"] ?? "0") ?? 0
                let total = range.upperBound + length
                if buffer.count >= total {
                    let body = Data(buffer[range.upperBound..<total])
                    buffer = Data(buffer.dropFirst(total))
                    return .response(Response(status: status, headers: headers, body: body))
                }
            }
            guard let remaining = Self.milliseconds(until: deadline) else { return .timeout }
            switch fill(timeout: remaining) {
            case .data: continue
            case .eof: return .eof
            case .reset: return .reset
            case .failure(let code): return .failure(code)
            case .timeout: return .timeout
            }
        }
    }

    private func blockingReadToEnd(_ timeoutMilliseconds: Int32) -> Ended {
        buffer = Data()
        let deadline = ContinuousClock.now + .milliseconds(timeoutMilliseconds)
        while true {
            guard let remaining = Self.milliseconds(until: deadline) else { return .timeout }
            switch fill(timeout: remaining) {
            case .data: buffer = Data()
            case .eof: return .eof
            case .reset: return .reset
            case .failure(let code): return .failure(code)
            case .timeout: return .timeout
            }
        }
    }

    private func blockingReadUntilClosed(_ timeoutMilliseconds: Int32) -> Ended {
        if !buffer.isEmpty { return .data }
        switch fill(timeout: timeoutMilliseconds) {
        case .data: return .data
        case .eof: return .eof
        case .reset: return .reset
        case .failure(let code): return .failure(code)
        case .timeout: return .timeout
        }
    }
}

func status(_ read: RawClient.Read) -> Int? {
    if case .response(let response) = read { return response.status }
    return nil
}

/// This machine's IPv4 addresses on ordinary interfaces. Point-to-point tunnels are left out
/// because VPN software can complete a TCP handshake on them without involving the listener.
func nonLoopbackIPv4Addresses() -> [String] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return [] }
    defer { freeifaddrs(head) }
    var found: [String] = []
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = cursor {
        let flags = Int32(entry.pointee.ifa_flags)
        if let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
           flags & IFF_UP != 0, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0 {
            var storage = address.pointee
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                    var inAddress = pointer.pointee.sin_addr
                    inet_ntop(AF_INET, &inAddress, &text, socklen_t(INET_ADDRSTRLEN))
                }
            }
            found.append(String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        cursor = entry.pointee.ifa_next
    }
    return found
}
