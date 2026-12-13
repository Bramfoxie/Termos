@testable import TermosSSH
import Foundation
import Testing

@Suite("Host keys", .serialized)
struct HostKeyTests {
    @Test("Unknown host accept records the key")
    func unknownAccept() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let expected = try await hostFingerprint(
            hostKeyPath: "\(context.server.directory)/host_ed.pub")
        let seen = LockedArray<SSHPrompt>()
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys(expected: [expected.keyType: expected.fingerprint], seen: seen))
        _ = try await connection.exec("echo hi", stdin: nil)
        await connection.close()
        let knownHosts = try String(
            contentsOfFile: "\(context.stateDirectory)/kh", encoding: .utf8)
        #expect(try await fingerprintOfFirstLine([knownHosts], context: context).fingerprint == expected.fingerprint)
        let unknowns = seen.all.filter {
            if case .hostKeyUnknown(let endpoint, let keyType, let fingerprint) = $0 {
                return endpoint.port == context.endpoint.port && keyType == expected.keyType
                    && fingerprint == expected.fingerprint
            }
            return false
        }
        #expect(unknowns.count == 1)
    }

    @Test("Unknown host decline fails closed")
    func unknownDecline() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        do {
            _ = try await makeTransport(context).connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
                jumpHosts: [],
                promptHandler: { _ in .decline })
            Issue.record("declined host key must fail")
        } catch let error as SSHError {
            #expect(error == .hostKeyRejected(endpoint: context.endpoint))
        }
        let knownHosts =
            (try? String(
                contentsOfFile: "\(context.stateDirectory)/kh", encoding: .utf8)) ?? ""
        #expect(knownHosts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(try await TestSupport.processesReferencing(context.stateDirectory).isEmpty)
    }

    @Test("An accepted key stays trusted when authentication fails")
    func acceptedKeySurvivesFailedLogin() async throws {
        let context = try makeContext(authorize: { [$0.ed25519Pub] })
        defer { context.cleanup() }
        let first = LockedArray<SSHPrompt>()
        await #expect(throws: SSHError.authenticationFailed(endpoint: context.endpoint)) {
            try await makeTransport(context).connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.ecdsaPEM, passphrase: nil)],
                jumpHosts: [],
                promptHandler: acceptHostKeys(seen: first))
        }
        #expect(first.all.count == 1)
        #expect(try nonEmptyLines(context.stateDirectory).count == 1)
        let second = LockedArray<SSHPrompt>()
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys(seen: second))
        await connection.close()
        #expect(second.all.isEmpty)
    }

    @Test("Changed host key accept reconnects cleanly")
    func changedAccept() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let first = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        _ = try await first.exec("echo one", stdin: nil)
        await first.close()
        let oldFingerprint = try await hostFingerprint(
            hostKeyPath: "\(context.server.directory)/host_ed.pub")
        try context.server.rotateHostKey()
        let newFingerprint = try await hostFingerprint(
            hostKeyPath: "\(context.server.directory)/host_ed.pub")
        #expect(oldFingerprint.fingerprint != newFingerprint.fingerprint)
        let seen = LockedArray<SSHPrompt>()
        let second = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: { prompt in
                seen.append(prompt)
                if case .hostKeyChanged(let endpoint, let keyType, let old, let new) = prompt {
                    guard endpoint.port == context.endpoint.port,
                        keyType == newFingerprint.keyType,
                        old == oldFingerprint.fingerprint,
                        new == newFingerprint.fingerprint
                    else { return .decline }
                    return .accept
                }
                return .decline
            })
        _ = try await second.exec("echo two", stdin: nil)
        await second.close()
        let thirdCalls = LockedArray<SSHPrompt>()
        let third = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: { prompt in
                thirdCalls.append(prompt)
                return .decline
            })
        _ = try await third.exec("echo three", stdin: nil)
        await third.close()
        #expect(thirdCalls.all.isEmpty)
        #expect(seen.all.count == 1)
    }

    @Test("Changed host key decline reports the change")
    func changedDecline() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let first = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        await first.close()
        try context.server.rotateHostKey()
        do {
            _ = try await makeTransport(context).connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
                jumpHosts: [],
                promptHandler: { prompt in
                    if case .hostKeyChanged = prompt { return .decline }
                    if case .hostKeyUnknown = prompt { return .accept }
                    return .decline
                })
            Issue.record("declined changed key must fail")
        } catch let error as SSHError {
            #expect(error == .hostKeyChanged(endpoint: context.endpoint))
        }
        #expect(try await TestSupport.processesReferencing(context.stateDirectory).isEmpty)
    }

    @Test("Accepted key is the only pinned line")
    func exactPinSingleLine() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let expected = try await hostFingerprint(
            hostKeyPath: "\(context.server.directory)/host_ed.pub")
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        _ = try await connection.exec("echo hi", stdin: nil)
        await connection.close()
        let lines = try nonEmptyLines(context.stateDirectory)
        #expect(lines.count == 1)
        let parsed = try await fingerprintOfFirstLine(lines, context: context)
        #expect(parsed.keyType == expected.keyType)
        #expect(parsed.fingerprint == expected.fingerprint)
    }

    @Test("Rotation replaces the stale line instead of adding")
    func rotationReplacesStaleLine() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let first = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        await first.close()
        #expect(try nonEmptyLines(context.stateDirectory).count == 1)
        try context.server.rotateHostKey()
        let newFingerprint = try await hostFingerprint(
            hostKeyPath: "\(context.server.directory)/host_ed.pub")
        let second = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        _ = try await second.exec("echo hi", stdin: nil)
        await second.close()
        let lines = try nonEmptyLines(context.stateDirectory)
        #expect(lines.count == 1)
        let parsed = try await fingerprintOfFirstLine(lines, context: context)
        #expect(parsed.keyType == newFingerprint.keyType)
        #expect(parsed.fingerprint == newFingerprint.fingerprint)
    }

    @Test("Hashed entries are found without prompting")
    func hashedEntriesWork() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        // Seed the file with the current key, then hash it like `ssh-keygen -H`.
        let kh = "\(context.stateDirectory)/kh"
        let first = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        await first.close()
        let seeded = try String(contentsOfFile: kh, encoding: .utf8)
        #expect(!seeded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        _ = try await hashKnownHosts(path: kh)
        let hashed = try String(contentsOfFile: kh, encoding: .utf8)
        #expect(hashed.contains("|1|"))
        let seen = LockedArray<SSHPrompt>()
        let second = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: { prompt in
                seen.append(prompt)
                return .decline
            })
        _ = try await second.exec("echo hi", stdin: nil)
        await second.close()
        #expect(
            seen.all.allSatisfy {
                if case .hostKeyUnknown = $0 { return false }
                if case .hostKeyChanged = $0 { return false }
                return true
            })
    }

    @Test("Unreadable trust store fails closed")
    func persistenceFailureFailsClosed() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        try? FileManager.default.removeItem(atPath: "\(context.stateDirectory)/kh")
        try FileManager.default.createDirectory(
            atPath: "\(context.stateDirectory)/kh", withIntermediateDirectories: false)
        do {
            _ = try await makeTransport(context).connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
                jumpHosts: [],
                promptHandler: acceptHostKeys())
            Issue.record("connect with a broken trust store must fail")
        } catch let error as SSHError {
            #expect(error == KnownHostsStore.failure)
        }
        #expect(try await TestSupport.processesReferencing(context.stateDirectory).isEmpty)
        try? FileManager.default.removeItem(atPath: "\(context.stateDirectory)/kh")
    }

    @Test func approvedPinCannotBePublishedToBrokenStore() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let store = context.stateDirectory + "/kh"
        await #expect(throws: KnownHostsStore.failure) {
            try await makeTransport(context).connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
                jumpHosts: [],
                promptHandler: { prompt in
                    guard case .hostKeyUnknown = prompt, mkdir(store, 0o700) == 0 else {
                        return .decline
                    }
                    return .accept
                })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: store).isEmpty)
        #expect(try await TestSupport.processesReferencing(context.stateDirectory).isEmpty)
    }

    @Test func inaccessibleRoutedTargetIsNeitherPromptedNorPinned() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let hop = try TestServer(authorizedKeys: [context.keys.ed25519Pub], allowTCPForwarding: false)
        defer { hop.stop() }
        try hop.start()
        let endpoint = SSHEndpoint(host: "127.0.0.1", port: hop.port, username: context.endpoint.username)
        let credential = SSHCredential.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)
        let seen = LockedArray<SSHPrompt>()
        await #expect(throws: SSHError.proxyFailed(jump: endpoint, target: context.endpoint)) {
            try await makeTransport(context).connect(
                to: context.endpoint, credentials: [credential],
                jumpHosts: [.init(endpoint: endpoint, credentials: [credential])],
                promptHandler: acceptHostKeys(seen: seen))
        }
        try #require(seen.all.count == 1)
        guard case .hostKeyUnknown(let actual, _, _) = seen.all[0] else {
            Issue.record("The jump host did not ask for trust")
            return
        }
        #expect(actual == endpoint)
        let pins = try KnownHostsStore.readStore(context.stateDirectory + "/kh")
        #expect(pins.count == 1)
        #expect(pins.first?.hasPrefix("[127.0.0.1]:\(hop.port) ") == true)
    }

    @Test("Concurrent first use converges on one pin")
    func concurrentPinsConverge() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let expected = try await hostFingerprint(
            hostKeyPath: "\(context.server.directory)/host_ed.pub")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    let connection = try await makeTransport(context).connect(
                        to: context.endpoint,
                        credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
                        jumpHosts: [],
                        promptHandler: acceptHostKeys())
                    _ = try await connection.exec("echo hi", stdin: nil)
                    await connection.close()
                }
            }
            try await group.waitForAll()
        }
        let lines = try nonEmptyLines(context.stateDirectory)
        #expect(lines.count == 1)
        let parsed = try await fingerprintOfFirstLine(lines, context: context)
        #expect(parsed.keyType == expected.keyType)
        #expect(parsed.fingerprint == expected.fingerprint)
    }

    @Test("Each port pins its own key")
    func perPortPins() async throws {
        let askpass = try skipIfMissingAskpass()
        let keys = try SharedKeys.shared.get()
        let first = try TestServer(authorizedKeys: [keys.ed25519Pub])
        try first.start()
        defer { first.stop() }
        let second = try TestServer(authorizedKeys: [keys.ed25519Pub])
        try second.start()
        defer { second.stop() }
        let username = ProcessInfo.processInfo.userName
        let stateDirectory = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: stateDirectory) }
        let firstFP = try await hostFingerprint(hostKeyPath: "\(first.directory)/host_ed.pub")
        let secondFP = try await hostFingerprint(hostKeyPath: "\(second.directory)/host_ed.pub")
        #expect(firstFP.fingerprint != secondFP.fingerprint)
        for port in [first.port, second.port] {
            let transport = OpenSSHTransport(
                configuration: OpenSSHConfiguration(
                    stateDirectory: stateDirectory, askpassPath: askpass))
            let connection = try await transport.connect(
                to: SSHEndpoint(host: "127.0.0.1", port: port, username: username),
                credentials: [.privateKey(pem: keys.ed25519PEM, passphrase: nil)],
                jumpHosts: [],
                promptHandler: acceptHostKeys())
            _ = try await connection.exec("echo hi", stdin: nil)
            await connection.close()
        }
        let lines = try nonEmptyLines(stateDirectory)
        #expect(lines.count == 2)
        let fingerprints = Set(
            try await withThrowingTaskGroup(of: String.self) { group in
                for line in lines {
                    group.addTask {
                        let result = try await ProcessRunner.run(
                            path: "/usr/bin/ssh-keygen",
                            arguments: ["/usr/bin/ssh-keygen", "-l", "-f", "-"],
                            environment: ["PATH": "/usr/bin:/bin"],
                            stdin: Data((line + "\n").utf8),
                            timeout: 15)
                        let text = String(data: result.stdout, encoding: .utf8) ?? ""
                        let parts = text.split(whereSeparator: { $0.isWhitespace })
                        return parts.count >= 2 ? String(parts[1]) : ""
                    }
                }
                var out: [String] = []
                for try await fp in group { out.append(fp) }
                return out
            })
        #expect(fingerprints == [firstFP.fingerprint, secondFP.fingerprint])
    }

    @Test("Rotation at the jump hop prompts for the hop")
    func hopRotation() async throws {
        let askpass = try skipIfMissingAskpass()
        let keys = try SharedKeys.shared.get()
        let hop = try TestServer(authorizedKeys: [keys.ed25519Pub])
        try hop.start()
        defer { hop.stop() }
        let target = try TestServer(authorizedKeys: [keys.protectedPub])
        try target.start()
        defer { target.stop() }
        let username = ProcessInfo.processInfo.userName
        let stateDirectory = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: stateDirectory) }
        func connect(
            promptHandler: @escaping SSHPromptHandler
        ) async throws -> any SSHConnection {
            let transport = OpenSSHTransport(
                configuration: OpenSSHConfiguration(
                    stateDirectory: stateDirectory, askpassPath: askpass))
            return try await transport.connect(
                to: SSHEndpoint(host: "127.0.0.1", port: target.port, username: username),
                credentials: [.privateKey(pem: keys.protectedPEM, passphrase: keys.passphrase)],
                jumpHosts: [
                    SSHJumpHost(
                        endpoint: SSHEndpoint(
                            host: "127.0.0.1", port: hop.port, username: username),
                        credentials: [.privateKey(pem: keys.ed25519PEM, passphrase: nil)])
                ],
                promptHandler: promptHandler)
        }
        let first = try await connect(promptHandler: acceptHostKeys())
        _ = try await first.exec("echo one", stdin: nil)
        await first.close()
        try hop.rotateHostKey()
        let hopFP = try await hostFingerprint(hostKeyPath: "\(hop.directory)/host_ed.pub")
        let seen = LockedArray<SSHPrompt>()
        let second = try await connect(promptHandler: { prompt in
            seen.append(prompt)
            if case .hostKeyChanged(let endpoint, let keyType, _, let fingerprint) = prompt,
                endpoint.port == hop.port, keyType == hopFP.keyType,
                fingerprint == hopFP.fingerprint
            {
                return .accept
            }
            return .decline
        })
        _ = try await second.exec("echo two", stdin: nil)
        await second.close()
        #expect(seen.all.count == 1)
    }
    @Test("Rotation of the target behind a jump asks once for the target")
    func targetRotationBehindJump() async throws {
        let askpass = try skipIfMissingAskpass()
        let keys = try SharedKeys.shared.get()
        let hop = try TestServer(authorizedKeys: [keys.ed25519Pub])
        try hop.start()
        defer { hop.stop() }
        let target = try TestServer(authorizedKeys: [keys.ed25519Pub])
        try target.start()
        defer { target.stop() }
        let username = ProcessInfo.processInfo.userName
        let stateDirectory = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: stateDirectory) }
        let hopEndpoint = SSHEndpoint(host: "127.0.0.1", port: hop.port, username: username)
        let targetEndpoint = SSHEndpoint(host: "127.0.0.1", port: target.port, username: username)
        let credential = SSHCredential.privateKey(pem: keys.ed25519PEM, passphrase: nil)
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(stateDirectory: stateDirectory, askpassPath: askpass))
        func connect(_ handler: @escaping SSHPromptHandler) async throws -> any SSHConnection {
            try await transport.connect(
                to: targetEndpoint, credentials: [credential],
                jumpHosts: [SSHJumpHost(endpoint: hopEndpoint, credentials: [credential])],
                promptHandler: handler)
        }
        let first = try await connect(acceptHostKeys())
        await first.close()
        let oldFP = try await hostFingerprint(hostKeyPath: "\(target.directory)/host_ed.pub")
        try target.rotateHostKey()
        let newFP = try await hostFingerprint(hostKeyPath: "\(target.directory)/host_ed.pub")
        let seen = LockedArray<SSHPrompt>()
        let second = try await connect(acceptHostKeys(seen: seen))
        #expect(try await second.exec("echo two", stdin: nil).stdoutText == "two\n")
        await second.close()
        try #require(seen.all.count == 1)
        guard case .hostKeyChanged(let endpoint, let keyType, let old, let new) = seen.all[0] else {
            Issue.record("Expected one changed-key prompt for the target, got \(seen.all)")
            return
        }
        #expect(endpoint == targetEndpoint)
        #expect(keyType == newFP.keyType)
        #expect(old == oldFP.fingerprint)
        #expect(new == newFP.fingerprint)
    }

    @Test("A host that adds a key type keeps its pinned algorithm")
    func addedHostKeyTypeKeepsPin() async throws {
        let askpass = try skipIfMissingAskpass()
        let keys = try SharedKeys.shared.get()
        let server = try TestServer(authorizedKeys: [keys.ed25519Pub], hostKeys: ["ecdsa"])
        try server.start()
        defer { server.stop() }
        let stateDirectory = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: stateDirectory) }
        let endpoint = SSHEndpoint(
            host: "127.0.0.1", port: server.port, username: ProcessInfo.processInfo.userName)
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(stateDirectory: stateDirectory, askpassPath: askpass))
        let credential = SSHCredential.privateKey(pem: keys.ed25519PEM, passphrase: nil)
        let first = try await transport.connect(
            to: endpoint, credentials: [credential], jumpHosts: [], promptHandler: acceptHostKeys())
        await first.close()
        let pinned = try nonEmptyLines(stateDirectory)
        try #require(pinned.count == 1)
        #expect(pinned[0].split(separator: " ")[1].hasPrefix("ecdsa-sha2-"))
        try server.setHostKeys(["ecdsa", "ed25519"])
        let seen = LockedArray<SSHPrompt>()
        let second = try await transport.connect(
            to: endpoint, credentials: [credential], jumpHosts: [],
            promptHandler: { prompt in
                seen.append(prompt)
                return .decline
            })
        #expect(try await second.exec("echo hi", stdin: nil).stdoutText == "hi\n")
        await second.close()
        #expect(seen.all.isEmpty)
        #expect(try nonEmptyLines(stateDirectory) == pinned)
    }

    @Test func failedTrustRenameRemovesTemporaryFile() throws {
        let root = try TestSupport.makeDirectory(named: "rename")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let destination = root + "/kh"
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
        let sentinel = URL(fileURLWithPath: destination + "/keep")
        try Data("keep".utf8).write(to: sentinel)
        #expect(throws: SSHError.invalidTrustStore) {
            try KnownHostsStore.install(["test key data"], file: destination)
        }
        #expect(try Data(contentsOf: sentinel) == Data("keep".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root) == ["kh"])
    }

    @Test func oversizedTrustStoreFailsOnReadAndWrite() throws {
        let root = try TestSupport.makeDirectory(named: "oversized")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let file = root + "/kh"
        let fd = open(file, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        defer { close(fd) }
        let oversized = KnownHostsStore.byteLimit + 1
        try #require(ftruncate(fd, off_t(oversized)) == 0)
        #expect(throws: SSHError.invalidTrustStore) { try KnownHostsStore.readStore(file) }
        #expect(throws: SSHError.invalidTrustStore) {
            try KnownHostsStore.install([String(repeating: "x", count: oversized)], file: file)
        }
        var info = stat()
        try #require(lstat(file, &info) == 0)
        #expect(info.st_size == oversized)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root) == ["kh"])
    }

    @Test("A pin replaced while connecting fails the attempt")
    func pinReplacedDuringConnect() async throws {
        let context = try makeContext(authorize: { [$0.protectedPub] })
        defer { context.cleanup() }
        let transport = makeTransport(context)
        let first = try await transport.connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.protectedPEM, passphrase: context.keys.passphrase)],
            jumpHosts: [], promptHandler: acceptHostKeys())
        await first.close()
        let store = context.stateDirectory + "/kh"
        let original = try KnownHostsStore.readStore(store)
        try #require(original.count == 1)
        let host = String(original[0].split(separator: " ")[0])
        let replacement = host + " " + context.keys.ed25519Pub.split(separator: " ").prefix(2).joined(separator: " ")
        await #expect(throws: SSHError.trustChangedDuringConnect) {
            _ = try await transport.connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.protectedPEM, passphrase: nil)],
                jumpHosts: [],
                promptHandler: { prompt in
                    guard case .keyPassphrase = prompt else { return .decline }
                    do {
                        try await KnownHostsStore.publish(
                            [.init(host: host, previous: original, candidate: replacement)], file: store)
                    } catch {
                        Issue.record(error)
                    }
                    return .value(context.keys.passphrase)
                })
        }
        #expect(try KnownHostsStore.readStore(store) == [replacement])
        #expect(try await TestSupport.processesReferencing(context.stateDirectory).isEmpty)
    }
}

private func nonEmptyLines(_ stateDirectory: String) throws -> [String] {
    let kh = (stateDirectory as NSString).appendingPathComponent("kh")
    return try String(contentsOfFile: kh, encoding: .utf8)
        .components(separatedBy: "\n")
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && !$0.hasPrefix("#") }
}

private func fingerprintOfFirstLine(
    _ lines: [String], context: ConnectionTestContext
) async throws -> (keyType: String, fingerprint: String) {
    let result = try await ProcessRunner.run(
        path: "/usr/bin/ssh-keygen",
        arguments: ["/usr/bin/ssh-keygen", "-l", "-f", "-"],
        environment: ["PATH": "/usr/bin:/bin"],
        stdin: Data((lines[0] + "\n").utf8),
        timeout: 15)
    let text =
        (String(data: result.stdout, encoding: .utf8) ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines)
    let parts = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    guard parts.count >= 4 else {
        throw TestError.socket
    }
    var keyType = parts[3]
    if keyType.hasPrefix("("), keyType.hasSuffix(")") {
        keyType = String(keyType.dropFirst().dropLast())
    }
    return (keyType, parts[1])
}

private func hashKnownHosts(path: String) async throws -> Int32 {
    let result = try await ProcessRunner.run(
        path: "/usr/bin/ssh-keygen",
        arguments: ["/usr/bin/ssh-keygen", "-H", "-f", path],
        environment: ["PATH": "/usr/bin:/bin"],
        timeout: 15)
    return result.exitCode
}
