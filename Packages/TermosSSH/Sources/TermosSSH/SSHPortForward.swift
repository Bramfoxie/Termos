import Foundation

/// The address a forward listens on.
public enum SSHBindAddress: Sendable, Hashable {
    /// 127.0.0.1.
    case loopback
    /// A numeric IPv4 or IPv6 address, such as 0.0.0.0 for every IPv4
    /// interface. Host names are rejected, so one forward is one socket.
    case address(String)
}

/// One TCP forward. Unix socket forwards are not supported.
public enum SSHPortForward: Sendable, Hashable {
    /// Listens on this Mac and connects to host and hostPort from the server.
    case local(bind: SSHBindAddress = .loopback, port: Int, host: String, hostPort: Int)
    /// Asks the server to listen and connects to host and hostPort from this
    /// Mac. Port 0 lets the server pick the port. The server's GatewayPorts
    /// setting decides the final bind: with `no` it listens on loopback
    /// whatever was asked, with `yes` on every interface. Its answer does not
    /// say which.
    case remote(bind: SSHBindAddress = .loopback, port: Int, host: String, hostPort: Int)
    /// A SOCKS4 and SOCKS5 proxy listening on this Mac. Every connection is
    /// opened from the server.
    case dynamic(bind: SSHBindAddress = .loopback, port: Int)

    public var bind: SSHBindAddress {
        switch self {
        case .local(let bind, _, _, _), .remote(let bind, _, _, _), .dynamic(let bind, _): bind
        }
    }

    public var port: Int {
        switch self {
        case .local(_, let port, _, _), .remote(_, let port, _, _), .dynamic(_, let port): port
        }
    }
}

public struct SSHActiveForward: Sendable, Hashable {
    public var forward: SSHPortForward
    /// The port that listens: the requested one, or the port the server
    /// allocated for a remote forward requested with port 0. A pending
    /// cancellation can have port 0 if the allocation reply was lost.
    public var port: Int
    /// The establish request failed after the master may have begun listening.
    public internal(set) var isPendingCancellation = false

    public init(forward: SSHPortForward, port: Int) {
        self.forward = forward
        self.port = port
    }
}

public enum SSHForwardFailure: String, Sendable, Equatable {
    /// Another socket on this Mac holds the address and port.
    /// OpenSSHConnection throws SSHError.localPortInUse instead, which
    /// names the process that holds the port.
    case localPortInUse
    /// This Mac refused the bind: a privileged port on a specific address,
    /// or an address no local interface has.
    case bindNotPermitted
    /// The server refused to listen: forwarding is disabled, the port is
    /// taken or the server does not permit it.
    case refusedByServer
    /// The same forward is already active on this connection.
    case alreadyActive
    /// The control master accepted the request but no listener was found.
    case notListening
    /// A port is out of range or an address or host is malformed. Local and
    /// dynamic forwards need a port from 1 to 65535.
    case invalidForward
}

extension SSHBindAddress {
    /// The numeric address and its family, or nil when malformed.
    var numeric: (family: Int32, text: String)? {
        switch self {
        case .loopback:
            return (AF_INET, "127.0.0.1")
        case .address(let text):
            var v4 = in_addr()
            if inet_pton(AF_INET, text, &v4) == 1 { return (AF_INET, text) }
            var v6 = in6_addr()
            if inet_pton(AF_INET6, text, &v6) == 1 { return (AF_INET6, text) }
            return nil
        }
    }

    /// The numeric address in network byte order with its family.
    var bytes: (family: Int32, address: [UInt8])? {
        guard let (family, text) = numeric else { return nil }
        if family == AF_INET {
            var address = in_addr()
            guard inet_pton(AF_INET, text, &address) == 1 else { return nil }
            return (family, withUnsafeBytes(of: address) { Array($0) })
        }
        var address = in6_addr()
        guard inet_pton(AF_INET6, text, &address) == 1 else { return nil }
        return (family, withUnsafeBytes(of: address) { Array($0) })
    }

    var specification: String? {
        numeric.map { $0.family == AF_INET6 ? "[\($0.text)]" : $0.text }
    }
}

extension SSHPortForward {
    var isRemote: Bool {
        if case .remote = self { return true }
        return false
    }

    /// The option and value for `ssh -O forward` and `ssh -O cancel`.
    func controlArguments() throws(SSHError) -> [String] {
        guard let bind = bind.specification else { throw .forwardFailed(.invalidForward) }
        func destination(_ host: String, _ port: Int) throws(SSHError) -> String {
            guard (1...65535).contains(port), (try? SSHInputValidation.validateHost(host)) != nil
            else { throw .forwardFailed(.invalidForward) }
            let name = KnownHostsStore.normalized(host)
            return (name.contains(":") ? "[\(name)]" : name) + ":\(port)"
        }
        switch self {
        case .local(_, let port, let host, let hostPort):
            guard (1...65535).contains(port) else { throw .forwardFailed(.invalidForward) }
            return ["-L", "\(bind):\(port):" + (try destination(host, hostPort))]
        case .remote(_, let port, let host, let hostPort):
            guard (0...65535).contains(port) else { throw .forwardFailed(.invalidForward) }
            return ["-R", "\(bind):\(port):" + (try destination(host, hostPort))]
        case .dynamic(_, let port):
            guard (1...65535).contains(port) else { throw .forwardFailed(.invalidForward) }
            return ["-D", "\(bind):\(port)"]
        }
    }
}
