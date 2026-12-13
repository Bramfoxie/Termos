@testable import TermosSSH
import Foundation
import Testing

/// Runs against the containers of Tests/Fixtures/docker. run.sh starts
/// them, exports their ports and sets TERMOS_DOCKER_TESTS=1.
@Suite(
    "Docker SSH servers", .serialized,
    .enabled(
        if: ProcessInfo.processInfo.environment["TERMOS_DOCKER_TESTS"] == "1",
        "run Tests/Fixtures/docker/run.sh"))
struct DockerTests {
    private static let user = "tester"

    private func variable(_ name: String) throws -> String {
        try #require(ProcessInfo.processInfo.environment[name], "missing \(name)")
    }

    private func endpoint(_ container: String) throws -> SSHEndpoint {
        let port = try #require(Int(try variable("TERMOS_DOCKER_PORT_" + container.uppercased())))
        return SSHEndpoint(host: "127.0.0.1", port: port, username: Self.user)
    }

    private func key() throws -> String {
        try String(contentsOfFile: try variable("TERMOS_DOCKER_KEY"), encoding: .utf8)
    }

    private func fixture(_ arguments: String...) async throws {
        let script = try variable("TERMOS_DOCKER_FIXTURE")
        let result = try await ProcessRunner.run(path: script, arguments: arguments, timeout: 120)
        #expect(result.exitCode == 0, "fixture \(arguments): \(String(decoding: result.stderr, as: UTF8.self))")
    }

    private func withState<Value>(
        masterTimeout: TimeInterval = 30,
        slots: Int = 8,
        _ body: (OpenSSHTransport, String) async throws -> Value
    ) async throws -> Value {
        let askpass = try skipIfMissingAskpass()
        let state = try TestSupport.makeDirectory(named: "docker")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: state, askpassPath: askpass, masterTimeout: masterTimeout,
                maxConcurrentExecs: slots))
        return try await body(transport, state)
    }

    @Test("Password login runs commands")
    func passwordLogin() async throws {
        try await withState { transport, _ in
            let connection = try await transport.connect(
                to: try endpoint("password"), credentials: [.password("fixture-pass")], jumpHosts: [],
                promptHandler: acceptHostKeys())
            #expect(try await connection.exec("id -un", stdin: nil).stdoutText == "tester\n")
            let input = Data((0..<300_000).map { UInt8($0 & 0xFF) })
            #expect(try await connection.exec("cat", stdin: input).stdout == input)
            let failed = try await connection.exec("echo out; echo err >&2; exit 7", stdin: nil)
            #expect(failed.stdoutText == "out\n")
            #expect(String(decoding: failed.stderr, as: UTF8.self) == "err\n")
            #expect(failed.exitStatus == 7)
            await connection.close()
        }
    }

    @Test("Subsystem channels use the authenticated Docker master")
    func subsystemChannels() async throws {
        try await withState(slots: 20) { transport, _ in
            let connection = try await transport.connect(
                to: try endpoint("password"), credentials: [.password("fixture-pass")],
                jumpHosts: [], promptHandler: acceptHostKeys())
            try await SubsystemTests.exercise(connection)
        }
    }

    /// The password container, or the inner container behind the jump.
    /// Both run a line echo service on their 127.0.0.1:7000.
    private func forwardSite(_ transport: OpenSSHTransport, container: String = "password", jump: Bool = false)
        throws -> ForwardSite
    {
        let target = jump ? SSHEndpoint(host: "inner", port: 22, username: Self.user) : try endpoint(container)
        let hops = jump ? [SSHJumpHost(endpoint: try endpoint("jump"), credentials: [.password("jump-pass")])] : []
        let password = jump ? "inner-pass" : "fixture-pass"
        return ForwardSite(
            connect: {
                try await transport.connect(
                    to: target, credentials: [.password(password)], jumpHosts: hops,
                    promptHandler: acceptHostKeys())
            },
            serviceHost: "127.0.0.1", servicePort: 7000,
            remoteClient: { host, port in "printf 'ping\\n' | nc -w 5 \(host) \(port)" },
            remotePort: { Int.random(in: 20000..<30000) })
    }

    @Test("Forwards carry data on a Docker server")
    func forwardRoundTrips() async throws {
        try await withState { transport, _ in
            let site = try forwardSite(transport)
            try await ForwardScenarios.roundTrips(site)
            try await ForwardScenarios.cancellation(site)
        }
    }

    @Test("Forwards through a Docker jump host")
    func forwardsThroughJump() async throws {
        try await withState { transport, _ in
            try await ForwardScenarios.roundTrips(try forwardSite(transport, jump: true))
        }
    }

    @Test("50 concurrent forwards and master death on a Docker server")
    func forwardConcurrencyAndDeath() async throws {
        try await withState { transport, _ in
            let site = try forwardSite(transport)
            try await ForwardScenarios.concurrency(site)
            try await ForwardScenarios.deathWithMaster(site)
        }
    }

    @Test("Docker servers refuse remote forwards that cannot listen")
    func refusedRemoteForwards() async throws {
        try await withState { transport, _ in
            let refusing = try await forwardSite(transport, container: "noforward").connect()
            try await ForwardScenarios.with(refusing) {
                await #expect(throws: SSHError.forwardFailed(.refusedByServer)) {
                    _ = try await refusing.addForward(.remote(port: 0, host: "127.0.0.1", hostPort: 22))
                }
            }
            let connection = try await forwardSite(transport).connect()
            try await ForwardScenarios.with(connection) {
                await #expect(throws: SSHError.forwardFailed(.refusedByServer)) {
                    _ = try await connection.addForward(.remote(port: 7000, host: "127.0.0.1", hostPort: 22))
                }
                #expect(await connection.activeForwards().isEmpty)
            }
        }
    }

    @Test("A remote forward binds a non-loopback address when the server allows it")
    func remoteNonLoopbackBind() async throws {
        try await withState { transport, _ in
            let site = try forwardSite(transport)
            let echo = try EchoServer()
            defer { echo.stop() }
            let connection = try await site.connect()
            try await ForwardScenarios.with(connection) {
                let address = try await connection.exec("hostname -i", stdin: nil).stdoutText
                    .split(separator: " ").first.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                let external = try #require(address)
                #expect(external != "127.0.0.1")
                let wildcard = try await connection.addForward(
                    .remote(bind: .address("0.0.0.0"), port: 0, host: "127.0.0.1", hostPort: echo.port))
                #expect(try await ForwardScenarios.remoteExchange(connection, site, host: external, port: wildcard.port) == "ping")
                let loopback = try await connection.addForward(.remote(port: 0, host: "127.0.0.1", hostPort: echo.port))
                #expect(try await ForwardScenarios.remoteExchange(connection, site, host: external, port: loopback.port) != "ping")
                #expect(try await ForwardScenarios.remoteExchange(connection, site, port: loopback.port) == "ping")
            }
        }
    }

    @Test("The master deadline excludes time waiting for a password")
    func passwordPromptPausesMasterDeadline() async throws {
        try await withState(masterTimeout: 2) { transport, _ in
            let target = try endpoint("password")
            let connection = try await transport.connect(
                to: target, credentials: [.none], jumpHosts: []
            ) { prompt in
                switch prompt {
                case .hostKeyUnknown: return .accept
                case .passwordAttempt:
                    try? await Task.sleep(for: .seconds(2.25))
                    return .value("fixture-pass")
                default: return .decline
                }
            }
            #expect(try await connection.exec("id -un", stdin: nil).stdoutText == "tester\n")
            await connection.close()
        }
    }

    @Test("A replaced pin cannot receive a password")
    func replacedPinBlocksPassword() async throws {
        try await withState { transport, state in
            let target = try endpoint("pin")
            let docker = try variable("TERMOS_DOCKER")
            let container = try variable("TERMOS_DOCKER_RUN") + "-pin"
            func logins() async throws -> Int {
                let logs = try await ProcessRunner.run(path: docker, arguments: ["logs", container], timeout: 10)
                try #require(logs.exitCode == 0)
                return String(decoding: logs.stdout + logs.stderr, as: UTF8.self)
                    .split(separator: "\n").filter { $0.contains("Accepted password for tester") }.count
            }
            try #require(try await logins() == 0)
            let connection = try await transport.connect(
                to: target, credentials: [.password("fixture-pass")], jumpHosts: [],
                promptHandler: acceptHostKeys())
            await connection.close()
            let deadline = ContinuousClock.now + .seconds(5)
            var baseline = try await logins()
            while baseline == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
                baseline = try await logins()
            }
            try #require(baseline == 1)
            let store = state + "/kh"
            let original = try KnownHostsStore.readStore(store)
            let line = try #require(original.first)
            let host = String(KnownHostsStore.fields(line)[0])
            let publicKey = try String(contentsOfFile: variable("TERMOS_DOCKER_KEY") + ".pub", encoding: .utf8)
            let replacement = host + " " + publicKey.split(separator: " ").prefix(2).joined(separator: " ")
            try #require(line != replacement)
            try #require(KnownHostsStore.fields(line)[1] == KnownHostsStore.fields(replacement)[1])
            let asked = LockedArray<SSHEndpoint>()
            await #expect(throws: SSHError.trustChangedDuringConnect) {
                try await transport.connect(to: target, credentials: [.none], jumpHosts: []) { prompt in
                    guard case let .passwordAttempt(endpoint, _, _) = prompt else { return .decline }
                    asked.append(endpoint)
                    do {
                        try await KnownHostsStore.publish(
                            [.init(host: host, previous: original, candidate: replacement)], file: store)
                    } catch {
                        Issue.record(error)
                    }
                    return .value("fixture-pass")
                }
            }
            #expect(asked.all == [target])
            #expect(try await logins() == baseline)
        }
    }

    @Test("A wrong password advances to the next one, and all wrong fails")
    func wrongThenRightPassword() async throws {
        try await withState { transport, _ in
            let target = try endpoint("password")
            let connection = try await transport.connect(
                to: target, credentials: [.password("wrong-pass"), .password("fixture-pass")], jumpHosts: [],
                promptHandler: acceptHostKeys())
            #expect(try await connection.exec("id -un", stdin: nil).stdoutText == "tester\n")
            await connection.close()
            await #expect(throws: SSHError.authenticationFailed(endpoint: target)) {
                try await transport.connect(
                    to: target, credentials: [.password("wrong-pass"), .password("other-pass")], jumpHosts: [],
                    promptHandler: acceptHostKeys())
            }
        }
    }

    @Test("A rejected password is asked again within one attempt")
    func passwordRetry() async throws {
        try await withState { transport, _ in
            let target = try endpoint("password")
            for credentials in [[SSHCredential.none], [.password("wrong-pass")]] {
                let attempts = LockedArray<Int>()
                let connection = try await transport.connect(
                    to: target, credentials: credentials, jumpHosts: []
                ) { prompt in
                    switch prompt {
                    case .hostKeyUnknown: return .accept
                    case .passwordAttempt(let endpoint, 0, let attempt) where endpoint == target:
                        attempts.append(attempt)
                        return .value(attempt < 3 ? "wrong-pass" : "fixture-pass")
                    default: return .decline
                    }
                }
                #expect(try await connection.exec("id -un", stdin: nil).stdoutText == "tester\n")
                await connection.close()
                #expect(attempts.all == (credentials.count == 1 && credentials[0].isNone ? [1, 2, 3] : [2, 3]))
            }
        }
    }

    @Test("Retrying a wrong password past the server's limit is reported as such")
    func tooManyPasswordAttempts() async throws {
        try await withState { transport, _ in
            let target = try endpoint("password")
            let attempts = LockedArray<Int>()
            await #expect(throws: SSHError.tooManyAuthenticationFailures(endpoint: target)) {
                try await transport.connect(
                    to: target, credentials: [.password("wrong-pass")], jumpHosts: []
                ) { prompt in
                    switch prompt {
                    case .hostKeyUnknown: return .accept
                    case .passwordAttempt(_, _, let attempt):
                        attempts.append(attempt)
                        return .value("wrong-pass")
                    default: return .decline
                    }
                }
            }
            #expect(attempts.all.count >= 2)
        }
    }

    @Test("Keyboard-interactive answers two challenges of one attempt")
    func keyboardInteractive() async throws {
        try await withState { transport, _ in
            let target = try endpoint("kbdint")
            let seen = LockedArray<SSHPrompt>()
            let connection = try await transport.connect(
                to: target, credentials: [.keyboardInteractive], jumpHosts: [],
                promptHandler: { prompt in
                    seen.append(prompt)
                    switch prompt {
                    case .hostKeyUnknown: return .accept
                    case .keyboardInteractive(_, _, _, let text):
                        return .value(text.contains("Verification code") ? "424242" : "kbd-pass")
                    default: return .decline
                    }
                })
            #expect(try await connection.exec("id -un", stdin: nil).stdoutText == "tester\n")
            await connection.close()
            let challenges = seen.all.compactMap { prompt -> (SSHEndpoint, Int, Int, String)? in
                guard case .keyboardInteractive(let endpoint, let hop, let challenge, let text) = prompt else {
                    return nil
                }
                return (endpoint, hop, challenge, text)
            }
            try #require(challenges.count == 2, "\(seen.all)")
            #expect(challenges.allSatisfy { $0.0 == target && $0.1 == 0 })
            #expect(challenges.map(\.2) == [1, 2])
            #expect(challenges[0].3.contains("Password"))
            #expect(challenges[1].3.contains("Verification code"))

            await #expect(throws: SSHError.tooManyAuthenticationFailures(endpoint: target)) {
                try await transport.connect(
                    to: target, credentials: [.keyboardInteractive], jumpHosts: [],
                    promptHandler: { prompt in
                        switch prompt {
                        case .hostKeyUnknown: .accept
                        case .keyboardInteractive(_, _, _, let text):
                            .value(text.contains("Verification code") ? "000000" : "kbd-pass")
                        default: .decline
                        }
                    })
            }
        }
    }

    @Test("A key followed by a password satisfies publickey,password")
    func keyThenPassword() async throws {
        try await withState { transport, _ in
            let target = try endpoint("keypass")
            let pem = try key()
            let given = try await transport.connect(
                to: target,
                credentials: [
                    .privateKeyWithAdditionalAuthentication(
                        pem: pem, passphrase: nil, authentication: .password("second-pass"))
                ], jumpHosts: [], promptHandler: acceptHostKeys())
            #expect(try await given.exec("id -un", stdin: nil).stdoutText == "tester\n")
            await given.close()

            let asked = LockedArray<SSHEndpoint>()
            let prompted = try await transport.connect(
                to: target,
                credentials: [
                    .privateKeyWithAdditionalAuthentication(pem: pem, passphrase: nil, authentication: .password(nil))
                ], jumpHosts: [],
                promptHandler: { prompt in
                    switch prompt {
                    case .hostKeyUnknown: return .accept
                    case .passwordAttempt(let endpoint, _, _):
                        asked.append(endpoint)
                        return .value("second-pass")
                    default: return .decline
                    }
                })
            #expect(try await prompted.exec("echo ok", stdin: nil).stdoutText == "ok\n")
            await prompted.close()
            #expect(asked.all == [target])

            await #expect(throws: SSHError.authenticationMethodsUnsupported(endpoint: target, offered: ["publickey"])) {
                try await transport.connect(
                    to: target, credentials: [.password("second-pass")], jumpHosts: [],
                    promptHandler: acceptHostKeys())
            }
        }
    }

    @Test("Jump and target take their own passwords")
    func jumpWithPasswords() async throws {
        try await withState { transport, _ in
            let jump = try endpoint("jump")
            let inner = SSHEndpoint(host: "inner", port: 22, username: Self.user)
            let seen = LockedArray<SSHPrompt>()
            let connection = try await transport.connect(
                to: inner, credentials: [.password("inner-pass")],
                jumpHosts: [SSHJumpHost(endpoint: jump, credentials: [.password("jump-pass")])],
                promptHandler: acceptHostKeys(seen: seen))
            let viaJump = try await connection.exec("hostname", stdin: nil).stdoutText
            await connection.close()
            let direct = try await transport.connect(
                to: jump, credentials: [.password("jump-pass")], jumpHosts: [], promptHandler: acceptHostKeys())
            let jumpName = try await direct.exec("hostname", stdin: nil).stdoutText
            await direct.close()
            #expect(!viaJump.isEmpty && viaJump != jumpName)
            let unknown = seen.all.compactMap { prompt -> SSHEndpoint? in
                if case .hostKeyUnknown(let endpoint, _, _) = prompt { return endpoint }
                return nil
            }
            #expect(unknown == [jump, inner])

            await #expect(throws: SSHError.authenticationFailed(endpoint: inner)) {
                try await transport.connect(
                    to: inner, credentials: [.password("jump-pass")],
                    jumpHosts: [SSHJumpHost(endpoint: jump, credentials: [.password("jump-pass")])],
                    promptHandler: acceptHostKeys())
            }
            await #expect(throws: SSHError.authenticationFailed(endpoint: jump)) {
                try await transport.connect(
                    to: inner, credentials: [.password("inner-pass")],
                    jumpHosts: [SSHJumpHost(endpoint: jump, credentials: [.password("inner-pass")])],
                    promptHandler: acceptHostKeys())
            }
        }
    }

    /// .none asks the prompt handler for the password.
    @Test("Hops on the same host get their own password prompts")
    func sameHostRoute() async throws {
        try await withState { transport, _ in
            let jump = try endpoint("jump")
            // Seen from the jump container, 127.0.0.1:22 is its own sshd.
            let target = SSHEndpoint(host: "127.0.0.1", port: 22, username: "other")
            let asked = LockedArray<SSHEndpoint>()
            let connection = try await transport.connect(
                to: target, credentials: [.none],
                jumpHosts: [SSHJumpHost(endpoint: jump, credentials: [.none])],
                promptHandler: { prompt in
                    switch prompt {
                    case .hostKeyUnknown: return .accept
                    case .passwordAttempt(let endpoint, _, _):
                        asked.append(endpoint)
                        return .value(endpoint == target ? "other-pass" : "jump-pass")
                    default: return .decline
                    }
                })
            #expect(try await connection.exec("id -un", stdin: nil).stdoutText == "other\n")
            await connection.close()
            #expect(asked.all == [jump, target])
        }
    }

    @Test("Cancelling connect during a password prompt ends it promptly")
    func cancelDuringPrompt() async throws {
        try await withState { transport, state in
            let target = try endpoint("password")
            let prompted = LockedBox(false)
            let attempt = Task {
                try await transport.connect(
                    to: target, credentials: [.none], jumpHosts: [],
                    promptHandler: { prompt in
                        switch prompt {
                        case .hostKeyUnknown: return .accept
                        case .passwordAttempt:
                            prompted.set(true)
                            try? await Task.sleep(for: .seconds(3600))
                            return .value("fixture-pass")
                        default: return .decline
                        }
                    })
            }
            let end = ContinuousClock.now + .seconds(20)
            while !prompted.get(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
            try #require(prompted.get())
            let start = ContinuousClock.now
            attempt.cancel()
            let outcome = try #require(await SessionTests.within(10) { try await attempt.value })
            #expect(throws: SSHError.cancelled) { _ = try outcome.get() }
            #expect(ContinuousClock.now - start < .seconds(5))
            let left = ((try? FileManager.default.contentsOfDirectory(atPath: state)) ?? [])
                .filter { $0.hasPrefix("c-") }
            #expect(left.isEmpty)
        }
    }

    @Test("Exec streams and shells work through a jump")
    func execAndShell() async throws {
        try await withState { transport, _ in
            let connection = try await transport.connect(
                to: SSHEndpoint(host: "inner", port: 22, username: Self.user),
                credentials: [.password("inner-pass")],
                jumpHosts: [SSHJumpHost(endpoint: try endpoint("jump"), credentials: [.password("jump-pass")])],
                promptHandler: acceptHostKeys())
            let size = 20 * 1024 * 1024
            let stream = try await connection.execStream("head -c \(size) /dev/zero")
            var total = 0
            while let chunk = try await stream.readStdout() { total += chunk.count }
            #expect(total == size)
            #expect(try await stream.exitStatus() == 0)

            let shell = try await connection.openShell(term: "xterm-256color", cols: 80, rows: 24)
            var transcript = Data()
            try await SessionTests.waitUntilReady(shell, transcript: &transcript)
            try await shell.write(Data("stty size; echo shell-$((6*7))\n".utf8))
            await SessionTests.readUntil(
                shell, timeout: 15, predicate: { $0.contains("shell-42") }, transcript: &transcript)
            let text = String(decoding: transcript, as: UTF8.self)
            #expect(text.contains("24 80"))
            #expect(text.contains("shell-42"))
            try await shell.write(Data("exit\n".utf8))
            // Drain to EOF so the slave can restore its terminal and exit.
            var rest = Data()
            await SessionTests.readUntil(shell, timeout: 15, predicate: { _ in false }, transcript: &rest)
            #expect(await SessionTests.waitForExitBounded(shell) == 0)
            await connection.close()
        }
    }

    @Test("Killing the server container is reported as connection loss")
    func containerKilled() async throws {
        try await withState { transport, _ in
            let connection = try await transport.connect(
                to: try endpoint("loss"), credentials: [.password("fixture-pass")], jumpHosts: [],
                promptHandler: acceptHostKeys())
            #expect(try await connection.exec("echo up", stdin: nil).stdoutText == "up\n")
            let states = Task { () -> SSHDisconnectReason? in
                for await state in connection.state {
                    if case .disconnected(let reason) = state { return reason }
                }
                return nil
            }
            let start = ContinuousClock.now
            try await fixture("kill", "loss")
            let reason = try #require(await SessionTests.within(60) { await states.value })
            #expect(try reason.get() == SSHDisconnectReason.lost(.connectionLost))
            #expect(ContinuousClock.now - start < .seconds(60))
            await #expect(throws: SSHError.connectionLost) {
                try await connection.exec("echo late", stdin: nil)
            }
            await connection.close()
            try await fixture("recreate", "loss")
        }
    }

    @Test("A recreated server with new host keys is a host key change")
    func hostKeyChange() async throws {
        try await withState { transport, state in
            let target = try endpoint("rotate")
            let first = try await transport.connect(
                to: target, credentials: [.password("fixture-pass")], jumpHosts: [],
                promptHandler: acceptHostKeys())
            await first.close()
            let pinned = try String(contentsOfFile: state + "/kh", encoding: .utf8)
            try await fixture("recreate", "rotate")

            let declined = LockedArray<SSHPrompt>()
            await #expect(throws: SSHError.hostKeyChanged(endpoint: target)) {
                try await transport.connect(
                    to: target, credentials: [.password("fixture-pass")], jumpHosts: [],
                    promptHandler: { prompt in
                        declined.append(prompt)
                        return .decline
                    })
            }
            #expect(declined.all.count == 1)
            guard case .hostKeyChanged(let endpoint, _, let old, let new) = declined.all.first else {
                Issue.record("expected a change prompt, got \(declined.all)")
                return
            }
            #expect(endpoint == target)
            #expect(old != nil && old != new)
            #expect(try String(contentsOfFile: state + "/kh", encoding: .utf8) == pinned)

            let accepted = try await transport.connect(
                to: target, credentials: [.password("fixture-pass")], jumpHosts: [],
                promptHandler: acceptHostKeys())
            #expect(try await accepted.exec("echo rotated", stdin: nil).stdoutText == "rotated\n")
            await accepted.close()
            #expect(try String(contentsOfFile: state + "/kh", encoding: .utf8) != pinned)
        }
    }
}

extension SSHCredential {
    fileprivate var isNone: Bool {
        if case .none = self { return true }
        return false
    }
}
