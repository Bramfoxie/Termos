@testable import TermosSSH
import CryptoKit
import Foundation
import Testing
import XCTest

struct ConnectionTestContext: Sendable {
    var server: TestServer
    var stateDirectory: String
    var askpass: String
    var endpoint: SSHEndpoint
    var keys: SharedKeys.Set

    func cleanup() {
        server.stop()
        try? FileManager.default.removeItem(atPath: stateDirectory)
    }
}

func makeContext(
    authenticationMethods: String = "any",
    allowTCPForwarding: Bool = true,
    extraOptions: [String] = [],
    authorize: (SharedKeys.Set) -> [String] = { [$0.ed25519Pub, $0.ecdsaPub, $0.rsaPub] }
) throws -> ConnectionTestContext {
    let askpass = try skipIfMissingAskpass()
    let keys = try SharedKeys.shared.get()
    let server = try TestServer(
        authorizedKeys: authorize(keys), authenticationMethods: authenticationMethods,
        allowTCPForwarding: allowTCPForwarding, extraOptions: extraOptions)
    try server.start()
    let stateDirectory = try TestSupport.makeDirectory(named: "state")
    return ConnectionTestContext(
        server: server,
        stateDirectory: stateDirectory,
        askpass: askpass,
        endpoint: SSHEndpoint(
            host: "127.0.0.1", port: server.port, username: ProcessInfo.processInfo.userName),
        keys: keys)
}

func makeTransport(_ context: ConnectionTestContext, systemAgent: String? = nil) -> OpenSSHTransport {
    OpenSSHTransport(
        configuration: OpenSSHConfiguration(
            stateDirectory: context.stateDirectory,
            askpassPath: context.askpass,
            systemAgentSocket: systemAgent))
}

func acceptHostKeys(
    expected: [String: String] = [:],
    seen: LockedArray<SSHPrompt>? = nil
) -> SSHPromptHandler {
    { prompt in
        seen?.append(prompt)
        switch prompt {
        case .hostKeyUnknown(_, let keyType, let fingerprint):
            if let want = expected[keyType] {
                guard want == fingerprint else { return .decline }
            }
            return .accept
        case .hostKeyChanged:
            return .accept
        default:
            return .decline
        }
    }
}

final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ item: Element) {
        lock.withLock { items.append(item) }
    }

    var all: [Element] {
        lock.withLock { items }
    }
}

func collectStates(
    _ connection: any SSHConnection, count: Int, timeout: TimeInterval = 15
) async -> [SSHConnectionState] {
    await withTaskGroup(of: [SSHConnectionState].self) { group in
        group.addTask {
            var result: [SSHConnectionState] = []
            for await state in connection.state {
                result.append(state)
                if result.count >= count { break }
                if case .disconnected = state { break }
            }
            return result
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(timeout))
            return []
        }
        defer { group.cancelAll() }
        return await group.next() ?? []
    }
}

func waitForDisconnected(
    _ connection: any SSHConnection, timeout: TimeInterval = 15
) async -> SSHConnectionState? {
    await collectStates(connection, count: Int.max, timeout: timeout).last
}

func hostFingerprint(hostKeyPath: String) async throws -> (keyType: String, fingerprint: String) {
    let result = try await ProcessRunner.run(
        path: "/usr/bin/ssh-keygen",
        arguments: ["/usr/bin/ssh-keygen", "-l", "-f", hostKeyPath],
        timeout: 15)
    let text = String(data: result.stdout, encoding: .utf8) ?? ""
    let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .whitespaces)
        .filter { !$0.isEmpty }
    var keyType = parts.count >= 4 ? parts[3] : ""
    if keyType.hasPrefix("("), keyType.hasSuffix(")") {
        keyType = String(keyType.dropFirst().dropLast())
    }
    return (keyType, parts.count >= 2 ? parts[1] : "")
}

@Suite("Connect failures", .serialized)
struct ConnectFailureTests {
    @Test("A server that closes before or after its banner", arguments: [false, true])
    func closedBeforeAuthentication(banner: Bool) async throws {
        let askpass = try skipIfMissingAskpass()
        let listener = try ClosingListener(banner: banner)
        defer { listener.stop() }
        let state = try TestSupport.makeDirectory(named: "closed")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let endpoint = SSHEndpoint(host: "127.0.0.1", port: listener.port, username: "tester")
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(stateDirectory: state, askpassPath: askpass))
        await #expect(throws: SSHError.connectionClosed(endpoint: endpoint)) {
            try await transport.connect(
                to: endpoint, credentials: [.password("unused")], jumpHosts: [], promptHandler: acceptHostKeys())
        }
    }

    @Test("A server that offers none of the credential's methods says which it offers")
    func methodsUnsupported() async throws {
        let context = try makeContext(authenticationMethods: "publickey")
        defer { context.cleanup() }
        await #expect(
            throws: SSHError.authenticationMethodsUnsupported(endpoint: context.endpoint, offered: ["publickey"])
        ) {
            try await makeTransport(context).connect(
                to: context.endpoint, credentials: [.password("unused"), .keyboardInteractive], jumpHosts: [],
                promptHandler: acceptHostKeys())
        }
        await #expect(throws: SSHError.authenticationFailed(endpoint: context.endpoint)) {
            try await makeTransport(context).connect(
                to: context.endpoint,
                credentials: [
                    .password("unused"),
                    .privateKey(pem: context.keys.protectedPEM, passphrase: context.keys.passphrase),
                ],
                jumpHosts: [], promptHandler: acceptHostKeys())
        }
    }
}

/// Accepts TCP connections on loopback and closes each one, after an SSH
/// banner when `banner` is set.
final class ClosingListener: @unchecked Sendable {
    let port: Int
    private let fd: Int32
    private let lock = NSLock()
    private var running = true

    init(banner: Bool) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TestError.socket }
        self.fd = fd
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else {
            Darwin.close(fd)
            throw TestError.socket
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&pfd, 1, 50) > 0 else { continue }
                let client = accept(fd, nil, nil)
                guard client >= 0 else { continue }
                if banner {
                    let line = Array("SSH-2.0-Closing\r\n".utf8)
                    _ = write(client, line, line.count)
                    usleep(100_000)
                }
                Darwin.close(client)
            }
            Darwin.close(fd)
        }
    }

    func stop() { lock.withLock { running = false } }
}

@Suite("Key authentication", .serialized)
struct KeyAuthTests {
    @Test("Connect with ed25519 key")
    func ed25519() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let states = await collectStates(connection, count: 4)
        #expect(states == [
            .connecting, .authenticating,
            .authenticatingHop(SSHHopProgress(index: 0, count: 1, endpoint: context.endpoint)), .connected,
        ])
        let result = try await connection.exec("echo hello", stdin: nil)
        #expect(result.stdoutText == "hello\n")
        #expect(result.exitStatus == 0)
        await connection.close()
    }

    @Test("Connect with ecdsa key")
    func ecdsa() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ecdsaPEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let result = try await connection.exec("echo hello", stdin: nil)
        #expect(result.stdoutText == "hello\n")
        await connection.close()
    }

    @Test("Connect with rsa key")
    func rsa() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.rsaPEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        let result = try await connection.exec("echo hello", stdin: nil)
        #expect(result.stdoutText == "hello\n")
        await connection.close()
    }

    @Test("Passphrase key with stored passphrase")
    func storedPassphrase() async throws {
        let context = try makeContext(authorize: { [$0.protectedPub] })
        defer { context.cleanup() }
        let seen = LockedArray<SSHPrompt>()
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [
                .privateKey(pem: context.keys.protectedPEM, passphrase: context.keys.passphrase)
            ],
            jumpHosts: [],
            promptHandler: acceptHostKeys(seen: seen))
        let result = try await connection.exec("echo hello", stdin: nil)
        #expect(result.stdoutText == "hello\n")
        #expect(!seen.all.contains { if case .keyPassphrase = $0 { return true }; return false })
        await connection.close()
    }

    @Test("Passphrase key with handler passphrase")
    func handlerPassphrase() async throws {
        let context = try makeContext(authorize: { [$0.protectedPub] })
        defer { context.cleanup() }
        let seen = LockedArray<SSHPrompt>()
        let passphrase = context.keys.passphrase
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [
                .privateKey(pem: context.keys.ecdsaPEM, passphrase: nil),
                .privateKey(pem: context.keys.protectedPEM, passphrase: nil),
            ],
            jumpHosts: [],
            promptHandler: { prompt in
                seen.append(prompt)
                switch prompt {
                case .hostKeyUnknown: return .accept
                case .keyPassphrase: return .value(passphrase)
                default: return .decline
                }
            })
        let result = try await connection.exec("echo hello", stdin: nil)
        #expect(result.stdoutText == "hello\n")
        let expected = publicKeyFingerprint(context.keys.protectedPub)
        let asked = seen.all.filter {
            guard case .keyPassphrase(let endpoint, 0, 1, let fingerprint) = $0 else { return false }
            return endpoint == context.endpoint && fingerprint == expected
        }
        #expect(asked.count == 1)
        await connection.close()
    }

    @Test("Wrong passphrase fails authentication")
    func wrongPassphrase() async throws {
        let context = try makeContext(authorize: { [$0.protectedPub] })
        defer { context.cleanup() }
        do {
            _ = try await makeTransport(context).connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.protectedPEM, passphrase: "wrong")],
                jumpHosts: [],
                promptHandler: acceptHostKeys())
            Issue.record("connect with a wrong passphrase must fail")
        } catch let error as SSHError {
            #expect(error == .keyLoadFailed(.wrongPassphrase))
        }
        let leftovers = try await TestSupport.processesReferencing(context.stateDirectory)
        #expect(leftovers.isEmpty)
    }

    @Test("A timed out passphrase is reported as a timeout")
    func passphraseTimeout() async throws {
        let context = try makeContext(authorize: { [$0.protectedPub] })
        defer { context.cleanup() }
        let transport = OpenSSHTransport(configuration: .init(
            stateDirectory: context.stateDirectory, askpassPath: context.askpass, promptTimeout: 0.2))
        let calls = LockedArray<Bool>()
        await #expect(throws: SSHError.keyLoadFailed(.timedOut)) {
            try await transport.connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.protectedPEM, passphrase: nil)],
                jumpHosts: []
            ) { prompt in
                if case .keyPassphrase = prompt {
                    calls.append(true)
                    try? await Task.sleep(for: .seconds(5))
                    return .value(context.keys.passphrase)
                }
                return await acceptHostKeys()(prompt)
            }
        }
        #expect(calls.all == [true])
    }

    @Test("Local key failures do not advance to the next credential")
    func localFailuresStop() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let valid = SSHCredential.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)
        let cases: [(SSHCredential, SSHPromptHandler, SSHError)] = [
            (.privateKey(pem: "not a key", passphrase: nil), acceptHostKeys(), .keyLoadFailed(.unreadableKey)),
            (.privateKey(pem: context.keys.protectedPEM, passphrase: "wrong"), acceptHostKeys(),
             .keyLoadFailed(.wrongPassphrase)),
            (.privateKey(pem: context.keys.protectedPEM, passphrase: nil), acceptHostKeys(),
             .keyLoadFailed(.passphraseDeclined)),
        ]
        for (failing, handler, expected) in cases {
            await #expect(throws: expected) {
                _ = try await makeTransport(context).connect(
                    to: context.endpoint, credentials: [failing, valid], jumpHosts: [],
                    promptHandler: handler)
            }
        }
        let empty = try TestSupport.makeDirectory(named: "tools")
        defer { try? FileManager.default.removeItem(atPath: empty) }
        let transport = OpenSSHTransport(configuration: OpenSSHConfiguration(
            sshDirectory: empty, stateDirectory: context.stateDirectory, askpassPath: context.askpass))
        await #expect(throws: SSHError.missingTool(path: empty + "/ssh")) {
            _ = try await transport.connect(
                to: context.endpoint, credentials: [valid], jumpHosts: [], promptHandler: acceptHostKeys())
        }
        #expect(try await TestSupport.processesReferencing(context.stateDirectory).isEmpty)
    }

    @Test("A local ssh-add launch failure stops fallback")
    func sshAddLaunchFailure() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let tools = try TestSupport.makeDirectory(named: "tools")
        defer { try? FileManager.default.removeItem(atPath: tools) }
        for name in ["ssh", "ssh-keygen", "ssh-agent"] {
            try FileManager.default.createSymbolicLink(
                atPath: tools + "/" + name, withDestinationPath: "/usr/bin/" + name)
        }
        let sshAdd = tools + "/ssh-add"
        try Data("#!/nonexistent/fixture-interpreter\n".utf8).write(to: URL(fileURLWithPath: sshAdd))
        try #require(chmod(sshAdd, 0o700) == 0)
        let transport = OpenSSHTransport(configuration: .init(
            sshDirectory: tools, stateDirectory: context.stateDirectory, askpassPath: context.askpass))
        await #expect(throws: SSHError.keyLoadFailed(.agentFailed)) {
            try await transport.connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil), .none],
                jumpHosts: [], promptHandler: acceptHostKeys())
        }
    }
}

/// The SHA256 fingerprint of an OpenSSH public key line, as ssh-keygen -l prints it.
func publicKeyFingerprint(_ line: String) -> String? {
    let fields = line.split(separator: " ")
    guard fields.count >= 2, let blob = Data(base64Encoded: String(fields[1])) else { return nil }
    return "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
}
