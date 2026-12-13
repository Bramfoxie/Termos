@testable import TermosSSH
import Foundation
import Testing

/// Blocking socket helpers. Each call runs on its own thread.
enum TCP {
    enum Failure: Error { case socket(Int32), closed, socks(UInt8) }

    static func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread { continuation.resume(with: Result { try body() }) }
        }
    }

    static func family(of address: String) -> Int32 {
        var v6 = in6_addr()
        return inet_pton(AF_INET6, address, &v6) == 1 ? AF_INET6 : AF_INET
    }

    static func withAddress<T>(_ address: String, _ port: Int, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        if family(of: address) == AF_INET6 {
            var storage = sockaddr_in6()
            storage.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            storage.sin6_family = sa_family_t(AF_INET6)
            storage.sin6_port = in_port_t(UInt16(port).bigEndian)
            _ = inet_pton(AF_INET6, address, &storage.sin6_addr)
            return withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        var storage = sockaddr_in()
        storage.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        storage.sin_family = sa_family_t(AF_INET)
        storage.sin_port = in_port_t(UInt16(port).bigEndian)
        _ = inet_pton(AF_INET, address, &storage.sin_addr)
        return withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    static func setTimeouts(_ fd: Int32, seconds: Int) {
        var interval = timeval(tv_sec: seconds, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &interval, size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &interval, size)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func connect(_ address: String, _ port: Int) throws -> Int32 {
        let fd = socket(family(of: address), SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket(errno) }
        setTimeouts(fd, seconds: 10)
        guard withAddress(address, port, { Darwin.connect(fd, $0, $1) }) == 0 else {
            let code = errno
            close(fd)
            throw Failure.socket(code)
        }
        return fd
    }

    static func send(_ fd: Int32, _ data: Data) throws {
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, data.count - offset) }
            guard n > 0 else { throw Failure.socket(errno) }
            offset += n
        }
    }

    static func receive(_ fd: Int32, count: Int) throws -> Data {
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: count)
        while out.count < count {
            let n = Darwin.read(fd, &buffer, count - out.count)
            guard n > 0 else { throw n == 0 ? Failure.closed : Failure.socket(errno) }
            out.append(contentsOf: buffer.prefix(n))
        }
        return out
    }

    static func receiveLine(_ fd: Int32) throws -> String {
        var out = Data()
        var byte: UInt8 = 0
        while out.count < 65536 {
            let n = Darwin.read(fd, &byte, 1)
            if n == 0 { break }
            guard n > 0 else { throw Failure.socket(errno) }
            if byte == 0x0A { break }
            out.append(byte)
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Sends one line and returns the line that comes back.
    static func exchange(_ address: String, _ port: Int, line: String = "ping") async throws -> String {
        try await blocking {
            let fd = try connect(address, port)
            defer { close(fd) }
            try send(fd, Data((line + "\n").utf8))
            return try receiveLine(fd)
        }
    }

    static func refuses(_ address: String, _ port: Int) async -> Bool {
        (try? await blocking { () -> Bool in
            do {
                close(try connect(address, port))
                return false
            } catch Failure.socket(let code) {
                return code == ECONNREFUSED
            }
        }) ?? false
    }

    /// RFC 1928 CONNECT by domain name through a SOCKS5 proxy, then one line exchange.
    static func socks5Exchange(proxy port: Int, host: String, hostPort: Int, line: String = "ping") async throws
        -> String
    {
        try await blocking {
            let fd = try connect("127.0.0.1", port)
            defer { close(fd) }
            try send(fd, Data([5, 1, 0]))
            guard try receive(fd, count: 2) == Data([5, 0]) else { throw Failure.socks(0xFF) }
            var request = Data([5, 1, 0, 3, UInt8(host.utf8.count)])
            request.append(contentsOf: host.utf8)
            request.append(contentsOf: [UInt8(hostPort >> 8), UInt8(hostPort & 0xFF)])
            try send(fd, request)
            let head = try receive(fd, count: 4)
            guard head[1] == 0 else { throw Failure.socks(head[1]) }
            let rest =
                switch head[3] {
                case 1: 4 + 2
                case 4: 16 + 2
                default: Int(try receive(fd, count: 1)[0]) + 2
                }
            _ = try receive(fd, count: rest)
            try send(fd, Data((line + "\n").utf8))
            return try receiveLine(fd)
        }
    }

    /// A listening socket the caller closes.
    static func listen(_ address: String = "127.0.0.1", port: Int = 0) throws -> (fd: Int32, port: Int) {
        let fd = socket(family(of: address), SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket(errno) }
        guard withAddress(address, port, { Darwin.bind(fd, $0, $1) }) == 0, Darwin.listen(fd, 64) == 0 else {
            let code = errno
            close(fd)
            throw Failure.socket(code)
        }
        var bound = sockaddr_in6()
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return (fd, Int(UInt16(bigEndian: bound.sin6_port)))
    }

    /// Distinct ports that were free on loopback when chosen.
    static func freePorts(_ count: Int) throws -> [Int] {
        var held: [Int32] = []
        defer { for fd in held { close(fd) } }
        var ports: [Int] = []
        for _ in 0..<count {
            let (fd, port) = try listen()
            held.append(fd)
            ports.append(port)
        }
        return ports
    }

    /// The first IPv4 address of an interface that is up and not loopback.
    static func externalIPv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var inet = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard inet_ntop(AF_INET, &inet, &text, socklen_t(text.count)) != nil else { continue }
            return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }
}

/// Answers each connection's first line with the same line, then closes.
final class EchoServer: @unchecked Sendable {
    let port: Int
    private let fd: Int32
    private let lock = NSLock()
    private var stopped = false
    private let done = DispatchSemaphore(value: 0)

    init() throws {
        (fd, port) = try TCP.listen()
        Thread.detachNewThread { [self] in serve() }
    }

    private func serve() {
        defer { done.signal() }
        while !lock.withLock({ stopped }) {
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 50) > 0 else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            Thread.detachNewThread {
                defer { close(client) }
                TCP.setTimeouts(client, seconds: 10)
                guard let line = try? TCP.receiveLine(client) else { return }
                try? TCP.send(client, Data((line + "\n").utf8))
            }
        }
    }

    func stop() {
        let first = lock.withLock {
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        done.wait()
        close(fd)
    }

    deinit { stop() }
}

/// What a forward scenario needs from its server.
struct ForwardSite: Sendable {
    var connect: @Sendable () async throws -> any SSHConnection
    /// A line echo service reachable from the server.
    var serviceHost: String
    var servicePort: Int
    /// A shell command run on the server that sends "ping" to host and port
    /// and prints the line it gets back.
    var remoteClient: @Sendable (_ host: String, _ port: Int) -> String
    /// Free ports on the server for fixed remote forwards.
    var remotePort: @Sendable () throws -> Int
}

enum ForwardScenarios {
    static func remoteExchange(_ connection: any SSHConnection, _ site: ForwardSite, host: String = "127.0.0.1", port: Int)
        async throws -> String
    {
        try await connection.exec(site.remoteClient(host, port), stdin: nil, timeout: 20).stdoutText
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Closes the connection on both paths and waits for it.
    @discardableResult
    static func with<T>(_ connection: any SSHConnection, _ body: () async throws -> T) async throws -> T {
        do {
            let value = try await body()
            await connection.close()
            return value
        } catch {
            await connection.close()
            throw error
        }
    }

    static func masterPID(_ connection: any SSHConnection) throws -> pid_t {
        try #require((connection as? OpenSSHConnection)?.master?.pid)
    }

    static func listening(_ connection: any SSHConnection, _ bind: SSHBindAddress = .loopback, port: Int) throws -> Bool {
        LocalListeners.owns(pid: try masterPID(connection), bind: bind, port: port)
    }

    /// Data through a local, a dynamic and two remote forwards, one of them on an allocated port.
    static func roundTrips(_ site: ForwardSite) async throws {
        let echo = try EchoServer()
        defer { echo.stop() }
        let connection = try await site.connect()
        try await with(connection) {
            let ports = try TCP.freePorts(2)
            let local = try await connection.addForward(
                .local(port: ports[0], host: site.serviceHost, hostPort: site.servicePort))
            #expect(local.port == ports[0])
            #expect(try await TCP.exchange("127.0.0.1", ports[0]) == "ping")

            let dynamic = try await connection.addForward(.dynamic(port: ports[1]))
            #expect(try await TCP.socks5Exchange(proxy: dynamic.port, host: site.serviceHost, hostPort: site.servicePort) == "ping")

            let allocated = try await connection.addForward(.remote(port: 0, host: "127.0.0.1", hostPort: echo.port))
            #expect((1...65535).contains(allocated.port))
            #expect(try await remoteExchange(connection, site, port: allocated.port) == "ping")

            let fixedPort = try site.remotePort()
            let fixed = try await connection.addForward(.remote(port: fixedPort, host: "127.0.0.1", hostPort: echo.port))
            #expect(fixed.port == fixedPort)
            #expect(try await remoteExchange(connection, site, port: fixedPort) == "ping")

            #expect(await connection.activeForwards() == [local, dynamic, allocated, fixed])
            await connection.close()
            #expect(await connection.activeForwards().isEmpty)
        }
    }

    /// Cancel closes each listener, keeps the others and is idempotent.
    static func cancellation(_ site: ForwardSite) async throws {
        let echo = try EchoServer()
        defer { echo.stop() }
        let connection = try await site.connect()
        try await with(connection) {
            let ports = try TCP.freePorts(2)
            let local = SSHPortForward.local(port: ports[0], host: site.serviceHost, hostPort: site.servicePort)
            let dynamic = SSHPortForward.dynamic(port: ports[1])
            let remote = SSHPortForward.remote(port: 0, host: "127.0.0.1", hostPort: echo.port)
            _ = try await connection.addForward(local)
            _ = try await connection.addForward(dynamic)
            let allocated = try await connection.addForward(remote).port

            try await connection.cancelForward(local)
            #expect(await TCP.refuses("127.0.0.1", ports[0]))
            #expect(try !listening(connection, port: ports[0]))
            #expect(try await TCP.socks5Exchange(proxy: ports[1], host: site.serviceHost, hostPort: site.servicePort) == "ping")
            try await connection.cancelForward(dynamic)
            #expect(await TCP.refuses("127.0.0.1", ports[1]))
            #expect(try await remoteExchange(connection, site, port: allocated) == "ping")
            try await connection.cancelForward(remote)
            let after = try await remoteExchange(connection, site, port: allocated)
            #expect(after != "ping")
            #expect(await connection.activeForwards().isEmpty)

            try await connection.cancelForward(local)
            try await connection.cancelForward(remote)
            try await connection.cancelForward(.dynamic(port: 1))
            _ = try await connection.addForward(local)
            #expect(try await TCP.exchange("127.0.0.1", ports[0]) == "ping")
            await connection.close()
        }
    }

    /// 50 forwards added concurrently, then cancelled concurrently, then
    /// conflicting requests for one forward.
    static func concurrency(_ site: ForwardSite) async throws {
        let connection = try await site.connect()
        try await with(connection) {
            let ports = try TCP.freePorts(51)
            let forwards = ports.prefix(50).map {
                SSHPortForward.local(port: $0, host: site.serviceHost, hostPort: site.servicePort)
            }
            try await withThrowingTaskGroup(of: SSHActiveForward.self) { group in
                for forward in forwards { group.addTask { try await connection.addForward(forward) } }
                var count = 0
                for try await _ in group { count += 1 }
                #expect(count == 50)
            }
            #expect(Set(await connection.activeForwards().map(\.forward)) == Set(forwards))
            for port in ports.prefix(50) { #expect(try listening(connection, port: port)) }
            #expect(try await TCP.exchange("127.0.0.1", ports[7]) == "ping")

            try await withThrowingTaskGroup(of: Void.self) { group in
                for forward in forwards {
                    group.addTask {
                        try await connection.cancelForward(forward)
                        try await connection.cancelForward(forward)
                    }
                }
                try await group.waitForAll()
            }
            #expect(await connection.activeForwards().isEmpty)
            for port in ports.prefix(50) { #expect(try !listening(connection, port: port)) }

            let contested = SSHPortForward.local(port: ports[50], host: site.serviceHost, hostPort: site.servicePort)
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<40 {
                    group.addTask {
                        if index.isMultiple(of: 2) {
                            _ = try? await connection.addForward(contested)
                        } else {
                            try? await connection.cancelForward(contested)
                        }
                    }
                }
            }
            let recorded = await connection.activeForwards().contains { $0.forward == contested }
            #expect(recorded == (try listening(connection, port: ports[50])))
            await connection.close()
        }
    }

    /// Killing the master ends every forward, reports loss once, and the
    /// same set can be added on a new connection.
    static func deathWithMaster(_ site: ForwardSite) async throws {
        let echo = try EchoServer()
        defer { echo.stop() }
        let ports = try TCP.freePorts(2)
        let remotePort = try site.remotePort()
        let set: [SSHPortForward] = [
            .local(port: ports[0], host: site.serviceHost, hostPort: site.servicePort),
            .dynamic(port: ports[1]),
            .remote(port: remotePort, host: "127.0.0.1", hostPort: echo.port),
        ]
        let connection = try await site.connect()
        let states = Task {
            var seen: [SSHConnectionState] = []
            for await state in connection.state { seen.append(state) }
            return seen
        }
        for forward in set { _ = try await connection.addForward(forward) }
        #expect(try await TCP.exchange("127.0.0.1", ports[0]) == "ping")
        try #require(kill(try masterPID(connection), SIGKILL) == 0)
        let seen = await states.value
        let losses = seen.filter {
            if case .disconnected(.lost) = $0 { return true }
            return false
        }
        #expect(losses.count == 1)
        #expect(seen.last == .disconnected(.lost(.connectionLost)))
        #expect(await connection.activeForwards().isEmpty)
        #expect(await TCP.refuses("127.0.0.1", ports[0]))
        #expect(await TCP.refuses("127.0.0.1", ports[1]))
        await #expect(throws: SSHError.connectionLost) { _ = try await connection.addForward(set[0]) }
        try await connection.cancelForward(set[0])

        let next = try await site.connect()
        try await with(next) {
            for forward in set { _ = try await next.addForward(forward) }
            #expect(try await TCP.exchange("127.0.0.1", ports[0]) == "ping")
            #expect(try await TCP.socks5Exchange(proxy: ports[1], host: site.serviceHost, hostPort: site.servicePort) == "ping")
            #expect(try await remoteExchange(next, site, port: remotePort) == "ping")
            await next.close()
        }
    }
}
