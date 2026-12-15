import Darwin
import Foundation
import TermosRouteCore
import Testing

/// Runs the helper as a separate, unprivileged process with a route table in memory, and checks
/// that it withdraws its routes however the app goes away.
@Suite(.serialized) struct HelperProcessTests {
    let directory: URL
    let journal: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("termos-route-helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        journal = directory.appendingPathComponent("journal")
    }

    /// The build products directory: the executables sit next to the test bundle.
    static var products: URL {
        var info = Dl_info()
        dladdr(#dsohandle, &info)
        var url = URL(fileURLWithPath: String(cString: info.dli_fname))
        while url.pathComponents.count > 1, url.pathExtension != "xctest" {
            url.deleteLastPathComponent()
        }
        return url.deletingLastPathComponent()
    }

    static var fake: String { products.appendingPathComponent("RouteHelperFake").path }
    static var helper: String { products.appendingPathComponent("termos-route-helper").path }

    @Test func routesAreWithdrawnWhenTheChannelCloses() throws {
        let helper = try Helper(journal: journal, seeds: [])
        try helper.add(["192.168.1.100/32", "10.20.0.0/16"])
        helper.closeChannel()
        try helper.waitForExit()
        #expect(try journalLines() == [
            "ADD 192.168.1.100/32 if:utun4", "ADD 10.20.0.0/16 if:utun4",
            "DEL 10.20.0.0/16", "DEL 192.168.1.100/32", "END endOfInput",
        ])
    }

    @Test func routesAreWithdrawnOnSIGTERM() throws {
        let helper = try Helper(journal: journal, seeds: [])
        try helper.add(["192.168.1.100/32"])
        kill(helper.pid, SIGTERM)
        try helper.waitForExit()
        #expect(try journalLines() == ["ADD 192.168.1.100/32 if:utun4", "DEL 192.168.1.100/32", "END signal(15)"])
    }

    @Test(arguments: [SIGINT, SIGHUP])
    func routesAreWithdrawnOnOtherSignals(_ number: Int32) throws {
        let helper = try Helper(journal: journal, seeds: [])
        try helper.add(["192.168.1.100/32"])
        kill(helper.pid, number)
        try helper.waitForExit()
        #expect(try journalLines().suffix(2) == ["DEL 192.168.1.100/32", "END signal(\(number))"])
    }

    @Test func replacedRoutesComeBackOnWithdrawal() throws {
        let helper = try Helper(journal: journal, seeds: ["10.20.0.0/16=gw:192.0.2.1"])
        try helper.send("ADD 1 10.20.0.0/16 if:utun4 1")
        #expect(try helper.readLine() == "OK 1 utun4")
        helper.closeChannel()
        try helper.waitForExit()
        #expect(try journalLines() == [
            "DEL 10.20.0.0/16", "ADD 10.20.0.0/16 if:utun4",
            "DEL 10.20.0.0/16", "ADD 10.20.0.0/16 gw:192.0.2.1", "END endOfInput",
        ])
    }

    @Test func oversizedInputEndsTheHelperAndWithdraws() throws {
        let helper = try Helper(journal: journal, seeds: [])
        try helper.add(["192.168.1.100/32"])
        try helper.send(String(repeating: "A", count: 4000))
        try helper.waitForExit()
        #expect(try journalLines().suffix(2) == ["DEL 192.168.1.100/32", "END badInput"])
    }

    @Test func malformedLinesAreAnsweredAndTheHelperGoesOn() throws {
        let helper = try Helper(journal: journal, seeds: [])
        try helper.send("ADD 1 0.0.0.0/0 if:utun4 0")
        #expect(try helper.readLine() == "ERR 1 forbidden default-route")
        try helper.send("ADD x")
        #expect(try helper.readLine() == "ERR 0 malformed")
        try helper.send("PING 2")
        #expect(try helper.readLine() == "OK 2")
        helper.closeChannel()
        try helper.waitForExit()
    }

    @Test func routesAreWithdrawnWhenTheClientIsKilled() throws {
        var output: [Int32] = [-1, -1]
        #expect(pipe(&output) == 0)
        let client = try spawn(Self.fake, ["client", Self.fake, journal.path, "192.168.1.100/32", "198.51.100.0/24"], stdout: output[1])
        close(output[1])
        let ready = try readLine(from: output[0], timeout: 10)
        close(output[0])
        let fields = ready.split(separator: " ")
        let helperPid = try #require(fields.count == 2 && fields[0] == "READY" ? pid_t(fields[1]) : nil)
        kill(client, SIGKILL)
        var status: Int32 = 0
        waitpid(client, &status, 0)
        try waitUntil(timeout: 10) { kill(helperPid, 0) != 0 && errno == ESRCH }
        let lines = try journalLines()
        #expect(lines.prefix(2) == ["ADD 192.168.1.100/32 if:utun4", "ADD 198.51.100.0/24 if:utun4"])
        #expect(lines.dropFirst(2).prefix(2) == ["DEL 198.51.100.0/24", "DEL 192.168.1.100/32"])
        #expect(lines.last == "END endOfInput" || lines.last == "END parentExited")
    }

    @Test func theRealHelperRefusesToRunUnprivileged() throws {
        #expect(try runToExit(Self.helper, ["--serve"]) == 77)
        #expect(try runToExit(Self.helper, []) == 64)
        #expect(try runToExit(Self.helper, ["--serve", "extra"]) == 64)
    }

    private func journalLines() throws -> [String] {
        try String(contentsOf: journal, encoding: .utf8).split(separator: "\n").map(String.init)
    }
}

/// The fake helper on a socket pair whose other end the test holds.
private final class Helper {
    let pid: pid_t
    private var socket: Int32
    private var buffer = LineBuffer()
    private var pending: [String] = []

    init(journal: URL, seeds: [String]) throws {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw ProcessError.failed("socketpair") }
        pid = try spawn(HelperProcessTests.fake, ["serve", journal.path] + seeds, stdin: pair[1], stdout: pair[1])
        close(pair[1])
        socket = pair[0]
        guard case .hello = HelperResponse.parse(try readLine()) else { throw ProcessError.failed("hello") }
    }

    deinit {
        if socket >= 0 { close(socket) }
        kill(pid, SIGKILL)
        var status: Int32 = 0
        waitpid(pid, &status, WNOHANG)
    }

    func add(_ networks: [String]) throws {
        for (index, network) in networks.enumerated() {
            try send("ADD \(index + 100) \(network) if:utun4 0")
            guard try readLine().hasPrefix("OK \(index + 100)") else { throw ProcessError.failed("add") }
        }
    }

    func send(_ line: String) throws {
        let bytes = Array((line + "\n").utf8)
        guard bytes.withUnsafeBytes({ write(socket, $0.baseAddress, $0.count) }) == bytes.count else {
            throw ProcessError.failed("write")
        }
    }

    func readLine() throws -> String {
        while pending.isEmpty {
            var poller = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 10_000) == 1 else { throw ProcessError.failed("timeout") }
            var bytes = [UInt8](repeating: 0, count: 512)
            let length = read(socket, &bytes, bytes.count)
            guard length > 0, case .success(let lines) = buffer.append(bytes[0..<length]) else { throw ProcessError.failed("read") }
            pending += lines
        }
        return pending.removeFirst()
    }

    func closeChannel() {
        close(socket)
        socket = -1
    }

    func waitForExit() throws {
        try waitUntil(timeout: 10) {
            var status: Int32 = 0
            return waitpid(pid, &status, WNOHANG) == pid
        }
    }
}

private enum ProcessError: Error {
    case failed(String)
}

private func spawn(_ path: String, _ arguments: [String], stdin: Int32? = nil, stdout: Int32? = nil) throws -> pid_t {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    if let stdin { posix_spawn_file_actions_adddup2(&actions, stdin, 0) } else { posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) }
    if let stdout { posix_spawn_file_actions_adddup2(&actions, stdout, 1) } else { posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0) }
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
    let argv = ([path] + arguments).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    guard posix_spawn(&pid, path, &actions, &attributes, argv, environ) == 0 else { throw ProcessError.failed("spawn \(path)") }
    return pid
}

private func runToExit(_ path: String, _ arguments: [String]) throws -> Int32 {
    let pid = try spawn(path, arguments)
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    return (status >> 8) & 0xff
}

private func readLine(from descriptor: Int32, timeout: Int32) throws -> String {
    var collected: [UInt8] = []
    var byte: UInt8 = 0
    while true {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, timeout * 1000) == 1, read(descriptor, &byte, 1) == 1 else { throw ProcessError.failed("read line") }
        if byte == 0x0a { return String(decoding: collected, as: UTF8.self) }
        collected.append(byte)
    }
}

private func waitUntil(timeout: Double, _ condition: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { throw ProcessError.failed("timeout") }
        usleep(20_000)
    }
}
