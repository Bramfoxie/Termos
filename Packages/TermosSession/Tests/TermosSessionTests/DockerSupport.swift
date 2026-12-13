import Darwin
import Foundation
import TermosSSH
@testable import TermosSession

enum DockerEnvironment {
    static var enabled: Bool { ProcessInfo.processInfo.environment["TERMOS_DOCKER_TESTS"] == "1" }

    static func variable(_ name: String) throws -> String {
        guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else {
            throw DockerTestError.missing(name)
        }
        return value
    }

    static func endpoint(_ container: String, user: String = "tester") throws -> SSHEndpoint {
        guard let port = Int(try variable("TERMOS_DOCKER_PORT_" + container.uppercased())) else {
            throw DockerTestError.missing(container)
        }
        return SSHEndpoint(host: "127.0.0.1", port: port, username: user)
    }

    static func key() throws -> String {
        try String(contentsOfFile: try variable("TERMOS_DOCKER_KEY"), encoding: .utf8)
    }

    static var askpass: String {
        if let path = ProcessInfo.processInfo.environment["TERMOS_ASKPASS_PATH"], !path.isEmpty { return path }
        return packageRoot.deletingLastPathComponent()
            .appendingPathComponent("TermosSSH/.build/debug/termos-askpass").path
    }

    static var packageRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }
        return url
    }

    /// A private state directory under the workspace temp area, removed by the caller.
    static func stateDirectory() throws -> String {
        let root = ProcessInfo.processInfo.environment["TERMOS_TEST_TMP"]
            ?? packageRoot.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(".agents/temp/session-tests").path
        try FileManager.default.createDirectory(
            atPath: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var template = (root + "/s-XXXXXX").utf8CString
        return try template.withUnsafeMutableBufferPointer { buffer in
            guard let directory = mkdtemp(buffer.baseAddress) else { throw DockerTestError.io("mkdtemp") }
            return String(cString: directory)
        }
    }

    /// Runs the docker CLI or the TermosSSH fixture script.
    @discardableResult
    static func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw DockerTestError.io("\(arguments): \(text)") }
        return text
    }

    static func fixture(_ arguments: String...) throws {
        try run(try variable("TERMOS_DOCKER_FIXTURE"), arguments)
    }

    static func docker(_ arguments: String...) throws -> String {
        try run(try variable("TERMOS_DOCKER"), arguments)
    }

    static func container(_ name: String) throws -> String {
        try variable("TERMOS_DOCKER_RUN") + "-" + name
    }
}

enum DockerTestError: Error {
    case missing(String)
    case io(String)
}

/// Routes and credentials given directly, so each test picks its server and secrets.
struct DirectResolver: RouteResolving {
    var routes: [ConnectTarget: ConnectionRoute]
    var credentials: [SSHEndpoint: [SSHCredential]]

    func route(for target: ConnectTarget) async throws -> ConnectionRoute {
        guard let route = routes[target] else { throw SessionFailure.hostNotFound }
        return route
    }

    func credentials(for hop: RouteHop) async throws -> [SSHCredential] {
        credentials[hop.endpoint] ?? [.none]
    }
}

/// Counts connects so tests can check that sessions share them.
final class CountingTransport: SSHTransport, @unchecked Sendable {
    let base: OpenSSHTransport
    let count = Locked(0)

    init(_ base: OpenSSHTransport) { self.base = base }

    func connect(
        to endpoint: SSHEndpoint, credentials: [SSHCredential], jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler
    ) async throws -> any SSHConnection {
        count.update { $0 += 1 }
        return try await base.connect(
            to: endpoint, credentials: credentials, jumpHosts: jumpHosts, promptHandler: promptHandler)
    }

    func connect(
        to endpoint: SSHEndpoint, credentials: [SSHCredential], jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler, onProgress: @escaping @Sendable (SSHConnectionState) -> Void
    ) async throws -> any SSHConnection {
        count.update { $0 += 1 }
        return try await base.connect(
            to: endpoint, credentials: credentials, jumpHosts: jumpHosts, promptHandler: promptHandler,
            onProgress: onProgress)
    }
}

/// Blocking TCP helpers for forward round trips.
enum TCP {
    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = loopback(port: 0)
        guard withSockaddr(&address, { bind(fd, $0, $1) }) == 0 else { throw DockerTestError.io("bind") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &length) }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    static func loopback(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    static func withSockaddr<T>(_ address: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    /// A listening socket on 127.0.0.1, for occupying a port.
    static func listen(port: Int) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = loopback(port: port)
        guard withSockaddr(&address, { bind(fd, $0, $1) }) == 0, Darwin.listen(fd, 8) == 0 else {
            close(fd)
            throw DockerTestError.io("listen \(port)")
        }
        return fd
    }

    static func connect(port: Int) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = loopback(port: port)
        guard withSockaddr(&address, { Darwin.connect(fd, $0, $1) }) == 0 else {
            close(fd)
            throw DockerTestError.io("connect \(port)")
        }
        return fd
    }

    static func send(_ fd: Int32, _ bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, bytes.count) }
    }

    static func receive(_ fd: Int32, count: Int) -> [UInt8] {
        var result: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while result.count < count {
            let n = read(fd, &buffer, min(buffer.count, count - result.count))
            if n <= 0 { break }
            result += buffer.prefix(n)
        }
        return result
    }

    /// Sends a line to the echo service behind `port` and returns the reply line.
    static func echo(port: Int, line: String = "ping") throws -> String {
        let fd = try connect(port: port)
        defer { close(fd) }
        send(fd, Array((line + "\n").utf8))
        return String(decoding: receive(fd, count: line.utf8.count + 1), as: UTF8.self)
    }

    /// Asks a SOCKS5 proxy on `port` for 127.0.0.1:`target` and echoes a line through it.
    static func socksEcho(port: Int, target: Int) throws -> String {
        let fd = try connect(port: port)
        defer { close(fd) }
        send(fd, [5, 1, 0])
        guard receive(fd, count: 2) == [5, 0] else { throw DockerTestError.io("socks greeting") }
        send(fd, [5, 1, 0, 1, 127, 0, 0, 1, UInt8(target >> 8), UInt8(target & 0xFF)])
        let reply = receive(fd, count: 10)
        guard reply.count == 10, reply[1] == 0 else { throw DockerTestError.io("socks connect \(reply)") }
        send(fd, Array("ping\n".utf8))
        return String(decoding: receive(fd, count: 5), as: UTF8.self)
    }

    /// Accepts one connection on a fresh local port and echoes one line back.
    static func oneShotEchoServer() throws -> (port: Int, done: Task<Void, Never>) {
        let port = try freePort()
        let fd = try listen(port: port)
        let task = Task.detached {
            defer { close(fd) }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var line: [UInt8] = []
            var byte: UInt8 = 0
            while read(client, &byte, 1) == 1 {
                line.append(byte)
                if byte == 10 { break }
            }
            send(client, line)
        }
        return (port, task)
    }
}

/// Resident memory of this process in bytes.
func residentMemory() -> Int {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Int(info.resident_size) : 0
}
