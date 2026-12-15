import Darwin
import TermosRouteCore

/// Changes the routing table by running `/sbin/route` with an argument list and an empty
/// environment, never through a shell, and reads it through a routing socket.
public final class SystemRouteBackend: RouteBackend {
    public static let routePath = "/sbin/route"
    /// A route command that takes longer is killed and counts as failed.
    static let timeoutMilliseconds: Int32 = 10_000

    public init() {}

    public func exactEntry(_ network: IPNetwork) -> RouteTableEntry? {
        try? RouteTable.exact(network)
    }

    public func add(_ network: IPNetwork, target: RouteTarget) throws(RouteCommandError) {
        try run(Self.arguments(.add, network, target))
    }

    public func delete(_ network: IPNetwork) throws(RouteCommandError) {
        try run(Self.arguments(.delete, network, nil))
    }

    public func interfaceExists(_ name: String) -> Bool {
        InterfaceName.exists(name)
    }

    public enum Command: String, Sendable { case add, delete }

    /// The arguments after the program name, such as `-n add -inet -host 192.0.2.5 -interface utun4`.
    public static func arguments(_ command: Command, _ network: IPNetwork, _ target: RouteTarget?) -> [String] {
        var arguments = ["-n", command.rawValue]
        switch network.family {
        case .v4:
            arguments.append("-inet")
            if network.isHost {
                arguments += ["-host", network.address.description]
            } else {
                let mask = IPAddress(family: .v4, bytes: [255, 255, 255, 255])!.masked(to: network.prefix)
                arguments += ["-net", network.address.description, "-netmask", mask.description]
            }
        case .v6:
            arguments.append("-inet6")
            if network.isHost {
                arguments += ["-host", network.address.description]
            } else {
                arguments += ["-net", network.address.description, "-prefixlen", String(network.prefix)]
            }
        }
        switch target {
        case .interface(let name): arguments += ["-interface", name]
        case .gateway(let gateway): arguments.append(gateway.description)
        case nil: break
        }
        return arguments
    }

    /// Classifies the output of a failed route command.
    static func error(fromOutput output: String) -> RouteCommandError {
        if output.contains("File exists") { return .exists }
        if output.contains("not in table") { return .notFound }
        if output.contains("unreachable") { return .unreachable }
        return .failed
    }

    private func run(_ arguments: [String]) throws(RouteCommandError) {
        var pipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipe) == 0 else { throw .failed }
        defer { if pipe[0] >= 0 { close(pipe[0]) } }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, pipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, pipe[1], 2)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // The child inherits no other descriptor, above all not the socket to the app.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)

        let argv = ([Self.routePath] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        let status = posix_spawn(&pid, Self.routePath, &actions, &attributes, argv, environment)
        close(pipe[1])
        guard status == 0 else { throw .failed }

        let output = Self.readOutput(pipe[0], deadline: Self.timeoutMilliseconds)
        if output == nil { kill(pid, SIGKILL) }
        var exitStatus: Int32 = 0
        while waitpid(pid, &exitStatus, 0) < 0 && errno == EINTR {}
        guard let output else { throw .failed }
        let exited = exitStatus & 0x7f == 0
        let code = (exitStatus >> 8) & 0xff
        guard exited, code == 0 else { throw Self.error(fromOutput: output) }
    }

    /// At most 2 KiB of output; nil when the command did not finish in time.
    private static func readOutput(_ descriptor: Int32, deadline: Int32) -> String? {
        var collected: [UInt8] = []
        var bytes = [UInt8](repeating: 0, count: 512)
        var remaining = deadline
        while true {
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let start = clock_gettime_nsec_np(CLOCK_MONOTONIC)
            let ready = poll(&poller, 1, remaining)
            if ready < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if ready == 0 { return nil }
            let length = read(descriptor, &bytes, bytes.count)
            if length <= 0 { break }
            if collected.count < 2048 { collected += bytes[0..<min(length, 2048 - collected.count)] }
            remaining -= Int32(min(Int64(remaining), Int64((clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1_000_000)))
            if remaining <= 0 { return nil }
        }
        return String(decoding: collected, as: UTF8.self)
    }
}
