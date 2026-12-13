@testable import TermosSSH
import Foundation
import Testing

@Suite struct ForwardRegistryTests {
    @Test func ordersRequestsWithinPerForwardAndConnectionLimits() async throws {
        let forwards = ForwardRegistry(maximumPerForward: 2, maximumRequests: 3)
        let blocked = Latch()
        defer { blocked.open() }
        let first = SSHPortForward.dynamic(port: 10001)
        let second = SSHPortForward.dynamic(port: 10002)
        let third = SSHPortForward.dynamic(port: 10003)
        @Sendable func enqueue(_ forward: SSHPortForward) -> Task<Void, any Error> {
            Task {
                try await forwards.ordered(forward, followsCancellation: true) {
                    await blocked.wait()
                }
            }
        }
        func waitForRequests(_ count: Int, for forward: SSHPortForward) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while forwards.requestCount(for: forward) < count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(forwards.requestCount(for: forward) == count)
        }
        func requireFull(_ forward: SSHPortForward) async throws {
            let result = try #require(await SessionTests.within(2) {
                try await forwards.ordered(forward, followsCancellation: true) {
                    await blocked.wait()
                }
            })
            #expect(throws: SSHError.execQueueFull) { try result.get() }
        }
        let firstRequests = [enqueue(first), enqueue(first)]
        try await waitForRequests(2, for: first)
        try await requireFull(first)
        let secondRequest = enqueue(second)
        try await waitForRequests(1, for: second)
        try await requireFull(third)
        blocked.open()
        for task in firstRequests + [secondRequest] { try await task.value }
        #expect(forwards.requestCount(for: first) == 0)
        #expect(forwards.requestCount(for: second) == 0)
        try await forwards.ordered(first, followsCancellation: true) {}
    }
}

@Suite("SSH port forwarding")
struct ForwardTests {
    /// A local sshd whose echo service is on this Mac's loopback.
    private func withSite(
        allowTCPForwarding: Bool = true, jump: Bool = false,
        _ body: (ForwardSite, ConnectionTestContext) async throws -> Void
    ) async throws {
        let context = try makeContext(allowTCPForwarding: allowTCPForwarding)
        defer { context.cleanup() }
        let echo = try EchoServer()
        defer { echo.stop() }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: context.stateDirectory, askpassPath: context.askpass))
        let credentials: [SSHCredential] = [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)]
        let site = ForwardSite(
            connect: {
                try await transport.connect(
                    to: context.endpoint, credentials: credentials,
                    jumpHosts: jump ? [SSHJumpHost(endpoint: context.endpoint, credentials: credentials)] : [],
                    promptHandler: acceptHostKeys())
            },
            serviceHost: "127.0.0.1", servicePort: echo.port,
            remoteClient: { host, port in
                let script =
                    "exec 3<>/dev/tcp/\(host)/\(port) && printf 'ping\\n' >&3 && IFS= read -r line <&3 && printf %s \"$line\""
                return "/bin/bash -c " + SSHRemoteCommand.quote(script)
            },
            remotePort: { try TCP.freePorts(1)[0] })
        try await body(site, context)
    }

    @Test("Data crosses local, dynamic and remote forwards on a connection without a session")
    func roundTrips() async throws {
        try await withSite { site, _ in try await ForwardScenarios.roundTrips(site) }
    }

    @Test("Cancel closes the listener and is idempotent")
    func cancellation() async throws {
        try await withSite { site, _ in try await ForwardScenarios.cancellation(site) }
    }

    @Test("50 forwards are added and cancelled concurrently")
    func concurrency() async throws {
        try await withSite { site, _ in try await ForwardScenarios.concurrency(site) }
    }

    @Test("Forwards die with the master and can be added again")
    func deathWithMaster() async throws {
        try await withSite { site, _ in try await ForwardScenarios.deathWithMaster(site) }
    }

    @Test("Forwards run through a jump host")
    func throughJumpHost() async throws {
        try await withSite(jump: true) { site, _ in try await ForwardScenarios.roundTrips(site) }
    }

    @Test("A taken local port fails with localPortInUse")
    func localPortInUse() async throws {
        try await withSite { site, _ in
            let connection = try await site.connect()
            try await ForwardScenarios.with(connection) {
                let (fd, port) = try TCP.listen()
                defer { close(fd) }
                let us = try #require(LocalListeners.holder(of: .loopback, port: port))
                #expect(us.pid == getpid())
                #expect(!us.processName.isEmpty)
                await #expect(throws: SSHError.localPortInUse(port: port, holder: us)) {
                    _ = try await connection.addForward(
                        .local(port: port, host: site.serviceHost, hostPort: site.servicePort))
                }
                await #expect(throws: SSHError.localPortInUse(port: port, holder: us)) {
                    _ = try await connection.addForward(.dynamic(port: port))
                }
                let free = try TCP.freePorts(1)[0]
                let first = SSHPortForward.local(port: free, host: site.serviceHost, hostPort: site.servicePort)
                _ = try await connection.addForward(first)
                await #expect(throws: SSHError.forwardFailed(.alreadyActive)) {
                    _ = try await connection.addForward(first)
                }
                let master = try #require((connection as? OpenSSHConnection)?.master?.pid)
                await #expect(
                    throws: SSHError.localPortInUse(port: free, holder: SSHPortHolder(pid: master, processName: "ssh"))
                ) {
                    _ = try await connection.addForward(.local(port: free, host: "localhost", hostPort: 9))
                }
                #expect(await connection.activeForwards().map(\.forward) == [first])
            }
        }
    }

    @Test("A bind this Mac refuses fails with bindNotPermitted")
    func bindNotPermitted() async throws {
        try await withSite { site, _ in
            let connection = try await site.connect()
            try await ForwardScenarios.with(connection) {
                await #expect(throws: SSHError.forwardFailed(.bindNotPermitted)) {
                    _ = try await connection.addForward(
                        .local(bind: .address("192.0.2.1"), port: 40000, host: site.serviceHost, hostPort: site.servicePort))
                }
                if geteuid() != 0 {
                    await #expect(throws: SSHError.forwardFailed(.bindNotPermitted)) {
                        _ = try await connection.addForward(.dynamic(port: 80))
                    }
                }
                #expect(await connection.activeForwards().isEmpty)
            }
        }
    }

    @Test("Malformed forwards are rejected before reaching OpenSSH")
    func invalidForwards() async throws {
        try await withSite { site, _ in
            let connection = try await site.connect()
            try await ForwardScenarios.with(connection) {
                let invalid: [SSHPortForward] = [
                    .local(port: 0, host: "127.0.0.1", hostPort: 22),
                    .dynamic(port: 0),
                    .local(port: 70000, host: "127.0.0.1", hostPort: 22),
                    .remote(port: -1, host: "127.0.0.1", hostPort: 22),
                    .remote(port: 0, host: "127.0.0.1", hostPort: 0),
                    .local(port: 4000, host: "a b", hostPort: 22),
                    .local(port: 4000, host: "/tmp/socket", hostPort: 22),
                    .local(port: 4000, host: "-oProxyCommand=x", hostPort: 22),
                    .local(bind: .address("localhost"), port: 4000, host: "127.0.0.1", hostPort: 22),
                    .dynamic(bind: .address("127.0.0.1:1"), port: 4000),
                ]
                for forward in invalid {
                    await #expect(throws: SSHError.forwardFailed(.invalidForward)) {
                        _ = try await connection.addForward(forward)
                    }
                    try await connection.cancelForward(forward)
                }
            }
        }
    }

    @Test("Remote forwards fail when the server refuses them")
    func refusedRemoteForward() async throws {
        try await withSite(allowTCPForwarding: false) { site, _ in
            let connection = try await site.connect()
            try await ForwardScenarios.with(connection) {
                await #expect(throws: SSHError.forwardFailed(.refusedByServer)) {
                    _ = try await connection.addForward(.remote(port: 0, host: "127.0.0.1", hostPort: 22))
                }
                #expect(await connection.activeForwards().isEmpty)
            }
        }
        try await withSite { site, context in
            let connection = try await site.connect()
            try await ForwardScenarios.with(connection) {
                await #expect(throws: SSHError.forwardFailed(.refusedByServer)) {
                    _ = try await connection.addForward(
                        .remote(port: context.server.port, host: "127.0.0.1", hostPort: 22))
                }
            }
        }
    }

    @Test("Explicit non-loopback binds listen where asked")
    func nonLoopbackBind() async throws {
        try await withSite { site, _ in
            let connection = try await site.connect()
            try await ForwardScenarios.with(connection) {
                let ports = try TCP.freePorts(2)
                let wildcard = SSHBindAddress.address("0.0.0.0")
                _ = try await connection.addForward(
                    .local(bind: wildcard, port: ports[0], host: site.serviceHost, hostPort: site.servicePort))
                #expect(try ForwardScenarios.listening(connection, wildcard, port: ports[0]))
                #expect(try !ForwardScenarios.listening(connection, port: ports[0]))
                #expect(try await TCP.exchange("127.0.0.1", ports[0]) == "ping")
                _ = try await connection.addForward(.dynamic(bind: wildcard, port: ports[1]))
                #expect(try ForwardScenarios.listening(connection, wildcard, port: ports[1]))

                let v6 = SSHBindAddress.address("::1")
                let v6Port = try TCP.freePorts(1)[0]
                _ = try await connection.addForward(
                    .local(bind: v6, port: v6Port, host: site.serviceHost, hostPort: site.servicePort))
                #expect(try ForwardScenarios.listening(connection, v6, port: v6Port))
                #expect(try await TCP.exchange("::1", v6Port) == "ping")

                if let external = TCP.externalIPv4() {
                    let address = SSHBindAddress.address(external)
                    let port = try TCP.freePorts(1)[0]
                    _ = try await connection.addForward(
                        .local(bind: address, port: port, host: site.serviceHost, hostPort: site.servicePort))
                    #expect(try ForwardScenarios.listening(connection, address, port: port))
                    #expect(try !ForwardScenarios.listening(connection, port: port))
                    try await connection.cancelForward(
                        .local(bind: address, port: port, host: site.serviceHost, hostPort: site.servicePort))
                    #expect(try !ForwardScenarios.listening(connection, address, port: port))
                }
            }
        }
    }

    @Test("Cancelling an add rolls the forward back")
    func cancelledAdd() async throws {
        try await withSite { site, _ in
            let connection = try await site.connect()
            try await ForwardScenarios.with(connection) {
                let port = try TCP.freePorts(1)[0]
                let forward = SSHPortForward.local(port: port, host: site.serviceHost, hostPort: site.servicePort)
                for delay in 0..<30 {
                    let adding = Task { try await connection.addForward(forward) }
                    try await Task.sleep(for: .milliseconds(delay))
                    adding.cancel()
                    let result = await adding.result
                    let recorded = await connection.activeForwards().contains { $0.forward == forward }
                    #expect(recorded == (try ForwardScenarios.listening(connection, port: port)))
                    if case .success = result {
                        #expect(recorded)
                        try await connection.cancelForward(forward)
                    } else {
                        #expect(!recorded)
                    }
                }
                _ = try await connection.addForward(forward)
                #expect(try await TCP.exchange("127.0.0.1", port) == "ping")
            }
        }
    }

    @Test("Closing the connection ends its forwards")
    func closeEndsForwards() async throws {
        try await withSite { site, _ in
            let connection = try await site.connect()
            let port = try TCP.freePorts(1)[0]
            let forward = SSHPortForward.local(port: port, host: site.serviceHost, hostPort: site.servicePort)
            _ = try await connection.addForward(forward)
            await connection.close()
            #expect(await connection.activeForwards().isEmpty)
            #expect(await TCP.refuses("127.0.0.1", port))
            await #expect(throws: SSHError.connectionLost) { _ = try await connection.addForward(forward) }
            try await connection.cancelForward(forward)
        }
    }

    @Test("Failed rollback stays visible until the listener is cancelled",
        arguments: ["retry", "cancel", "close"])
    func failedRollback(recovery: String) async throws {
        try await withSite { site, context in
            let connection = try #require(try await site.connect() as? OpenSSHConnection)
            try await ForwardScenarios.with(connection) {
                let port = try TCP.freePorts(1)[0]
                let forward = SSHPortForward.local(port: port, host: site.serviceHost, hostPort: site.servicePort)
                let canCancel = LockedBox(false)
                let didListen = LockedBox(false)
                let attempts = LockedArray<Bool>()
                let timeout = SSHError.timedOut(endpoint: context.endpoint)
                connection.forwards.controlHook = { arguments, run in
                    if arguments[1] == "forward" {
                        let result = try await run()
                        guard result.exitCode == 0 else { return result }
                        didListen.set(true)
                        if recovery == "cancel" { try await Task.sleep(for: .seconds(10)) }
                        throw timeout
                    }
                    let permitted = canCancel.get()
                    attempts.append(permitted)
                    if !permitted { throw timeout }
                    return try await run()
                }
                if recovery == "cancel" {
                    let adding = Task { try await connection.addForward(forward) }
                    defer { adding.cancel() }
                    let deadline = ContinuousClock.now + .seconds(5)
                    while !didListen.get(), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    try #require(didListen.get())
                    adding.cancel()
                    await #expect(throws: SSHError.cancelled) { try await adding.value }
                } else {
                    await #expect(throws: timeout) { try await connection.addForward(forward) }
                }
                #expect(attempts.all.first == false)
                #expect(try ForwardScenarios.listening(connection, port: port))
                let pending = try #require(await connection.activeForwards().first)
                #expect(pending.forward == forward)
                #expect(pending.port == port)
                #expect(pending.isPendingCancellation)

                if recovery == "close" {
                    await connection.close()
                } else {
                    if recovery == "cancel" {
                        await #expect(throws: timeout) { try await connection.cancelForward(forward) }
                    }
                    canCancel.set(true)
                    if recovery == "cancel" {
                        try await connection.cancelForward(forward)
                    }
                    let deadline = ContinuousClock.now + .seconds(5)
                    while !(await connection.activeForwards()).isEmpty, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(attempts.all.contains(true))
                }
                #expect(await connection.activeForwards().isEmpty)
                #expect(await TCP.refuses("127.0.0.1", port))
            }
        }
    }
}

@Suite struct PortHolderTests {
    @Test("A socket shared with a younger process is attributed to its opener")
    func sharedSocketNamesTheOpener() async throws {
        let (fd, port) = try TCP.listen()
        defer { close(fd) }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try #require(posix_spawn_file_actions_init(&actions) == 0)
        defer { posix_spawn_file_actions_destroy(&actions) }
        try #require(posix_spawnattr_init(&attributes) == 0)
        defer { posix_spawnattr_destroy(&attributes) }
        try #require(posix_spawn_file_actions_adddup2(&actions, fd, 3) == 0)
        try #require(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0)
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("30"), nil]
        defer { for pointer in argv { free(pointer) } }
        var child: pid_t = 0
        try #require(posix_spawn(&child, "/bin/sleep", &actions, &attributes, &argv, nil) == 0)
        let status = ChildStatus(child)
        defer { _ = status.terminateBlocking() }
        let end = ContinuousClock.now + .seconds(5)
        while !LocalListeners.owns(pid: child, bind: .loopback, port: port), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(LocalListeners.owns(pid: child, bind: .loopback, port: port))
        #expect(LocalListeners.holder(of: .loopback, port: port)?.pid == getpid())
    }
}
