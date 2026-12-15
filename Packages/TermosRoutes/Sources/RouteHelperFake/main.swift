import Darwin
import RouteHelperTesting
import TermosRouteCore
import TermosRouteHelperKit

// Test support, never shipped.
//
//   serve <journal> [<cidr>=<target> ...]
//     Serves the helper protocol on standard input and output with a route table in memory.
//     The listed routes exist before it starts, as routes the helper did not add.
//     Watches its parent like the real helper.
//
//   client <fake path> <journal> <cidr> ...
//     Starts `serve` on a socket pair, adds a route to utun4 for each network, prints
//     `READY <helper pid>` and waits to be killed.

func fail(_ message: String) -> Never {
    _ = "\(message)\n".withCString { fputs($0, stderr) }
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else { fail("usage: serve <journal> | client <fake> <journal> <cidr>...") }

switch arguments[1] {
case "serve":
    let journal = open(arguments[2], O_WRONLY | O_CREAT | O_APPEND, 0o600)
    guard journal >= 0 else { fail("journal") }
    let backend = MemoryRouteBackend(journal: journal)
    for seed in arguments.dropFirst(3) {
        let parts = seed.split(separator: "=", maxSplits: 1)
        guard parts.count == 2, let network = IPNetwork(parts[0]), let target = RouteTarget(parts[1]) else { fail("seed") }
        backend.seed(network, target: target)
    }
    let ending = HelperRunLoop.run(input: 0, output: 1, helper: RouteHelper(backend: backend), parent: getppid())
    let line = "END \(ending)\n"
    _ = line.withCString { write(journal, $0, strlen($0)) }
    fsync(journal)
    exit(0)

case "client":
    guard arguments.count >= 5 else { fail("client needs networks") }
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { fail("socketpair") }
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawn_file_actions_adddup2(&actions, pair[1], 0)
    posix_spawn_file_actions_adddup2(&actions, pair[1], 1)
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
    let argv = [arguments[2], "serve", arguments[3]].map { strdup($0) } + [nil]
    var pid: pid_t = 0
    guard posix_spawn(&pid, arguments[2], &actions, &attributes, argv, environ) == 0 else { fail("spawn") }
    close(pair[1])
    let socket = pair[0]
    var buffer = LineBuffer()
    var bytes = [UInt8](repeating: 0, count: 512)
    func nextLine() -> String {
        while true {
            let length = read(socket, &bytes, bytes.count)
            guard length > 0 else { fail("helper closed") }
            guard case .success(let lines) = buffer.append(bytes[0..<length]) else { fail("bad line") }
            if let line = lines.first { return line }
        }
    }
    guard case .hello = HelperResponse.parse(nextLine()) else { fail("no hello") }
    for (index, cidr) in arguments.dropFirst(4).enumerated() {
        guard let network = IPNetwork(cidr) else { fail("network") }
        let request = HelperRequest.add(seq: index + 1, network: network, target: .interface("utun4"), replace: false).line + "\n"
        _ = request.withCString { write(socket, $0, strlen($0)) }
        guard case .ok = HelperResponse.parse(nextLine()) else { fail("add failed") }
    }
    let ready = "READY \(pid)\n"
    _ = ready.withCString { write(1, $0, strlen($0)) }
    while true { pause() }

default:
    fail("unknown mode")
}
