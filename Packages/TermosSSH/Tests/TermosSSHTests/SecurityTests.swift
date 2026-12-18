import Foundation
import Testing

@testable import TermosSSH

@Suite(.serialized)
struct SecurityTests {
    @Test func mixedKeysOnIPv6() async throws {
        let keys = try SharedKeys.shared.get()
        let server = try TestServer(authorizedKeys: [keys.ed25519Pub], ipv6: true, multipleAlgorithms: true)
        defer { server.stop() }
        try server.start()
        let state = try TestSupport.makeDirectory(named: "ipv6")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let transport = OpenSSHTransport(configuration: .init(
            stateDirectory: state, askpassPath: try TestSupport.askpassPath()))
        let seen = LockedArray<SSHPrompt>()
        for host in ["[::1]", "::1"] {
            let connection = try await transport.connect(
                to: SSHEndpoint(host: host, port: server.port, username: ProcessInfo.processInfo.userName),
                credentials: [.privateKey(pem: keys.ed25519PEM, passphrase: nil)], jumpHosts: [],
                promptHandler: acceptHostKeys(seen: seen))
            await connection.close()
        }
        try #require(seen.all.count == 1)
        guard case .hostKeyUnknown(_, let type, let approved) = seen.all[0] else {
            Issue.record("Expected first trust")
            return
        }
        let file = state + "/kh"
        let lines = try KnownHostsStore.readStore(file)
        try #require(lines.count == 1)
        #expect(lines[0].hasPrefix("[::1]:\(server.port) "))
        let actual = try await hostFingerprint(hostKeyPath: file)
        #expect(actual.fingerprint == approved)
        #expect(actual.keyType == type)
    }

    @Test func slaveConfigNamesTheRealEndpoint() async throws {
        let ctx = try makeContext()
        defer { ctx.cleanup() }
        let transport = OpenSSHTransport(
            configuration: .init(stateDirectory: ctx.stateDirectory, askpassPath: ctx.askpass))
        let raw = try await transport.connect(
            to: ctx.endpoint,
            credentials: [.privateKey(pem: ctx.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [], promptHandler: acceptHostKeys())
        let connection = try #require(raw as? OpenSSHConnection)
        let config = try String(contentsOfFile: connection.paths.slaveConfigFile, encoding: .utf8)
        await connection.close()
        #expect(config.contains("HostName \"\(ctx.endpoint.host)\""))
        #expect(config.contains("Port \(ctx.endpoint.port)"))
        #expect(config.contains("User \"\(ctx.endpoint.username)\""))
        #expect(!config.contains("invalid.invalid"))
        #expect(config.contains("ProxyCommand /usr/bin/false"))
    }

    @Test func rejectedSavedPasswordPromptReportsAttemptTwo() async throws {
        let ctx = try makeContext(authenticationMethods: "password")
        defer { ctx.cleanup() }
        let transport = OpenSSHTransport(
            configuration: .init(stateDirectory: ctx.stateDirectory, askpassPath: ctx.askpass))
        let attempts = LockedArray<Int>()
        do {
            _ = try await transport.connect(
                to: ctx.endpoint, credentials: [.password("saved-wrong"), .none], jumpHosts: [],
                promptHandler: { prompt in
                    switch prompt {
                    case .hostKeyUnknown: return .accept
                    case .passwordAttempt(_, _, let attempt):
                        attempts.append(attempt)
                        return .decline
                    default: return .decline
                    }
                })
            Issue.record("Connect with a declined password must fail")
        } catch {
            #expect(attempts.all == [2])
        }
    }

    @Test func everyConfiguredPasswordIsTriedBeforeTheUserIsAsked() async throws {
        let ctx = try makeContext(authenticationMethods: "password")
        defer { ctx.cleanup() }
        let transport = OpenSSHTransport(
            configuration: .init(stateDirectory: ctx.stateDirectory, askpassPath: ctx.askpass))
        let attempts = LockedArray<Int>()
        do {
            _ = try await transport.connect(
                to: ctx.endpoint, credentials: [.password("first-wrong"), .password("second-wrong")], jumpHosts: [],
                promptHandler: { prompt in
                    switch prompt {
                    case .hostKeyUnknown: return .accept
                    case .passwordAttempt(_, _, let attempt):
                        attempts.append(attempt)
                        return .decline
                    default: return .decline
                    }
                })
            Issue.record("Connect with a declined password must fail")
        } catch {
            // Both configured passwords were rejected, so the first question is the third attempt.
            #expect(attempts.all == [3])
        }
    }

    @Test func bindConflict() throws {
        let first = try TestServer(authorizedKeys: [])
        defer { first.stop() }
        try first.start()
        let second = try TestServer(authorizedKeys: [], preferredPort: first.port)
        defer { second.stop() }
        try second.start()
        #expect(first.port != second.port)
    }

    @Test func secretsStayOutOfRuntime() async throws {
        let ctx = try makeContext { [$0.protectedPub] }
        defer { ctx.cleanup() }
        let password = UUID().uuidString
        let connection = try await makeTransport(ctx).connect(
            to: ctx.endpoint,
            credentials: [.password(password), .privateKey(pem: ctx.keys.protectedPEM, passphrase: ctx.keys.passphrase)],
            jumpHosts: [], promptHandler: acceptHostKeys())
        let native = try #require(connection as? OpenSSHConnection)
        let processes = try await TestSupport.processTree(try #require(native.master).supervisorPID)
        #expect(processes.contains { $0.contains("ControlMaster=yes") })
        #expect(!(try await TestSupport.processesReferencing(native.paths.directory)).isEmpty)
        #expect(!processes.contains { $0.contains("ssh-agent") })
        var runtime = processes.joined() + native.baseEnvironment.values.joined()
        for file in try FileManager.default.contentsOfDirectory(atPath: native.paths.directory) {
            let path = native.paths.directory + "/" + file
            var info = stat()
            if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
                runtime += try String(contentsOfFile: path, encoding: .utf8)
            }
        }
        await connection.close()
        for secret in [password, ctx.keys.passphrase, ctx.keys.protectedPEM] {
            let leaked = runtime.contains(secret)
            #expect(!leaked)
        }
    }

    @Test func liveAuthenticationChildrenKeepSecretsOutOfEnvironment() async throws {
        let ctx = try makeContext(authorize: { [$0.protectedPub] })
        defer { ctx.cleanup() }
        let passphraseRead = LockedArray<Bool>()
        let connection = try await makeTransport(ctx).connect(
            to: ctx.endpoint,
            credentials: [.privateKey(pem: ctx.keys.protectedPEM, passphrase: nil)], jumpHosts: []
        ) { prompt in
            if case .keyPassphrase = prompt {
                do {
                    try await verifyEnvironment(
                        root: ctx.stateDirectory, executable: "/usr/bin/ssh-add ",
                        excluded: [ctx.keys.passphrase, "BEGIN OPENSSH PRIVATE KEY"])
                    passphraseRead.append(true)
                } catch { Issue.record(error) }
                return .value(ctx.keys.passphrase)
            }
            return await acceptHostKeys()(prompt)
        }
        await connection.close()
        #expect(passphraseRead.all == [true])

        let checked = LockedArray<SSHEndpoint>()
        let invalidPassword = UUID().uuidString
        await #expect(throws: SSHError.authenticationFailed(endpoint: ctx.endpoint)) {
            try await makeTransport(ctx).connect(
                to: ctx.endpoint, credentials: [.none], jumpHosts: []
            ) { prompt in
                guard case let .passwordAttempt(endpoint, _, 1) = prompt else { return .decline }
                do {
                    try await verifyEnvironment(
                        root: ctx.stateDirectory, executable: "/usr/bin/ssh -F ",
                        excluded: [invalidPassword])
                    checked.append(endpoint)
                } catch { Issue.record(error) }
                return .value(invalidPassword)
            }
        }
        #expect(checked.all == [ctx.endpoint])
    }

    private func verifyEnvironment(root: String, executable: String, excluded: [String]) async throws {
        let processes = try await TestSupport.processesReferencing(root)
        let owned = processes.compactMap { line -> String? in
            let columns = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard columns.count == 2, columns[1].contains("termos-askpass --supervise"),
                columns[1].contains(" " + executable)
            else { return nil }
            return String(columns[0])
        }
        let pid = try #require(owned.first)
        let result = try await ProcessRunner.run(
            path: "/bin/ps", arguments: ["-Eww", "-p", pid, "-o", "command="], timeout: 5)
        try #require(result.exitCode == 0)
        let listing = String(decoding: result.stdout, as: UTF8.self)
        let includesEnvironment = listing.contains("TERMOS_ASKPASS_TOKEN=")
        try #require(includesEnvironment)
        for secret in excluded {
            let includesSecret = listing.contains(secret)
            #expect(!includesSecret)
        }
    }

    @Test func strictRetryRejectsAnotherKey() async throws {
        let ctx = try makeContext()
        defer { ctx.cleanup() }
        let transport = makeTransport(ctx)
        let credentials: [SSHCredential] = [.privateKey(pem: ctx.keys.ed25519PEM, passphrase: nil)]
        let first = try await transport.connect(to: ctx.endpoint, credentials: credentials, jumpHosts: [], promptHandler: acceptHostKeys())
        await first.close()
        let url = URL(fileURLWithPath: ctx.stateDirectory + "/kh")
        let original = try Data(contentsOf: url)
        try ctx.server.rotateHostKey()
        let changed = LockedArray<String>()
        await #expect(throws: SSHError.hostKeyChanged(endpoint: ctx.endpoint)) {
            try await transport.connect(to: ctx.endpoint, credentials: credentials, jumpHosts: []) { prompt in
                guard case .hostKeyChanged(_, _, _, let accepted) = prompt else { return .decline }
                do {
                    try ctx.server.rotateHostKey()
                    changed.append(accepted)
                    return .accept
                } catch {
                    Issue.record(error)
                    return .decline
                }
            }
        }
        #expect(changed.all.count == 1)
        #expect(try Data(contentsOf: url) != original)
        #expect(try await storedFingerprints(url.path) == changed.all)
    }

    @Test func failedRotationPreservesHash() async throws {
        let ctx = try makeContext()
        defer { ctx.cleanup() }
        let transport = makeTransport(ctx)
        let good: [SSHCredential] = [.privateKey(pem: ctx.keys.ed25519PEM, passphrase: nil)]
        let first = try await transport.connect(
            to: ctx.endpoint, credentials: good, jumpHosts: [], promptHandler: acceptHostKeys())
        await first.close()
        let file = ctx.stateDirectory + "/kh"
        let result = try await ProcessRunner.run(
            path: "/usr/bin/ssh-keygen", arguments: ["-H", "-f", file])
        #expect(result.exitCode == 0)
        let old = try String(contentsOfFile: file, encoding: .utf8)
        try ctx.server.rotateHostKey()
        await #expect(throws: SSHError.keyLoadFailed(.unreadableKey)) {
            try await transport.connect(
                to: ctx.endpoint, credentials: [.privateKey(pem: "invalid", passphrase: nil)],
                jumpHosts: [], promptHandler: acceptHostKeys())
        }
        let accepted = try String(contentsOfFile: file, encoding: .utf8)
        #expect(accepted != old)
        #expect(accepted.split(separator: " ").first == old.split(separator: " ").first)
        let second = try await transport.connect(
            to: ctx.endpoint, credentials: good, jumpHosts: [], promptHandler: acceptHostKeys())
        await second.close()
        let changed = try String(contentsOfFile: file, encoding: .utf8)
        #expect(changed != old)
        #expect(changed.hasPrefix("|1|"))
        #expect(changed.split(separator: " ").first == old.split(separator: " ").first)
    }

    @Test func trustStringRefusalAndProgress() async throws {
        let ctx = try makeContext()
        defer { ctx.cleanup() }
        let states = LockedArray<SSHConnectionState>()
        let transport: any SSHTransport = makeTransport(ctx)
        let rejection = SSHError.hostKeyRejected(endpoint: ctx.endpoint)
        await #expect(throws: rejection) {
            try await transport.connect(
                to: ctx.endpoint, credentials: [.none], jumpHosts: [],
                promptHandler: { _ in .value("yes") }, onProgress: { states.append($0) })
        }
        #expect(states.all == [
            .connecting, .authenticating,
            .authenticatingHop(SSHHopProgress(index: 0, count: 1, endpoint: ctx.endpoint)),
            .disconnected(.lost(rejection)),
        ])
        #expect(!FileManager.default.fileExists(atPath: ctx.stateDirectory + "/kh"))
    }

    @Test func failedHopDoesNotAdvanceTarget() async throws {
        let ctx = try makeContext()
        defer { ctx.cleanup() }
        let destination = SSHEndpoint(host: "127.0.0.1", port: 1, username: "unreachable")
        let seen = LockedArray<SSHPrompt>()
        await #expect(throws: SSHError.authenticationFailed(endpoint: ctx.endpoint)) {
            try await makeTransport(ctx).connect(
                to: destination, credentials: [.agent, .none],
                jumpHosts: [
                    SSHJumpHost(
                        endpoint: ctx.endpoint,
                        credentials: [.privateKey(pem: ctx.keys.protectedPEM, passphrase: ctx.keys.passphrase)])
                ],
                promptHandler: acceptHostKeys(seen: seen))
        }
        #expect(seen.all.count == 1)
    }

    @Test func missingSocketAndInvalidInput() async throws {
        let ctx = try makeContext()
        defer { ctx.cleanup() }
        let state = try TestSupport.makeDirectory(prefix: " ")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let transport = OpenSSHTransport(
            configuration: .init(stateDirectory: state, askpassPath: ctx.askpass))
        let raw = try await transport.connect(
            to: ctx.endpoint, credentials: [.privateKey(pem: ctx.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [], promptHandler: acceptHostKeys())
        let connection = try #require(raw as? OpenSSHConnection)
        await #expect(throws: SSHError.unknown(text: "Invalid command")) {
            try await connection.exec("echo\0bad", stdin: nil)
        }
        #expect(try await connection.exec("echo one\necho two", stdin: nil).stdoutText == "one\ntwo\n")
        #expect(try await connection.exec("printf '%s' 'a\nb'", stdin: nil).stdoutText == "a\nb")
        // The socket disappears after the loss check, so the slave starts
        // without a master and must fail closed instead of dialing directly.
        let socket = connection.paths.controlSocket
        let proxyMarker = state + "/proxy-started"
        let config = connection.paths.slaveConfigFile
        let slave = try String(contentsOfFile: config, encoding: .utf8)
        let failingProxy = "ProxyCommand /usr/bin/false"
        try #require(slave.contains(failingProxy))
        let instrumentedProxy =
            "ProxyCommand /usr/bin/touch " + SSHRemoteCommand.quote(proxyMarker)
        try slave.replacingOccurrences(of: failingProxy, with: instrumentedProxy)
            .write(toFile: config, atomically: true, encoding: .utf8)
        connection.beforeSlaveLaunch = { unlink(socket) }
        let start = ContinuousClock.now
        await #expect(throws: SSHError.connectionLost) { try await connection.exec("true", stdin: nil) }
        #expect(FileManager.default.fileExists(atPath: proxyMarker))
        #expect(start.duration(to: .now) < .seconds(5))
        #expect(await waitForDisconnected(connection) == .disconnected(.lost(.connectionLost)))
        await connection.close()
    }

    @Test func storeSerialization() async throws {
        let root = try TestSupport.makeDirectory(named: "trust")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let file = root + "/kh"
        let key = try SharedKeys.shared.get().ed25519Pub
            .split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<16 {
                group.addTask {
                    let name = "host\(i)"
                    try await KnownHostsStore.publish(
                        [.init(host: name, previous: [], candidate: name + " " + key)],
                        file: file)
                }
            }
            try await group.waitForAll()
        }
        #expect(try KnownHostsStore.readStore(file).count == 16)
        let invalid = Data([255])
        try invalid.write(to: URL(fileURLWithPath: file))
        await #expect(throws: KnownHostsStore.failure) {
            try await KnownHostsStore.publish([], file: file)
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: file)) == invalid)
    }

    @Test func unchangedPinCannotCommitAfterRotation() async throws {
        let root = try TestSupport.makeDirectory(named: "pin-race")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let file = root + "/kh"
        let keys = try SharedKeys.shared.get()
        let host = "localhost"
        func pin(_ key: String) -> String {
            host + " " + key.split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")
        }
        let original = pin(keys.ed25519Pub)
        let replacement = pin(keys.protectedPub)
        try await KnownHostsStore.publish([.init(host: host, previous: [], candidate: original)], file: file)
        let used = KnownHostsStore.Update(host: host, previous: [original], candidate: original)
        try await KnownHostsStore.publish(
            [.init(host: host, previous: [original], candidate: replacement)], file: file)
        await #expect(throws: SSHError.trustChangedDuringConnect) {
            try await KnownHostsStore.publish([used], file: file)
        }
        #expect(try KnownHostsStore.readStore(file) == [replacement])
    }

    @Test func malformedHashFailsAtRead() throws {
        let root = try TestSupport.makeDirectory(named: "malformed-pin")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let key = try SharedKeys.shared.get().ed25519Pub
        let file = root + "/kh"
        try ("|1|invalid|hash " + key).write(toFile: file, atomically: true, encoding: .utf8)
        #expect(throws: SSHError.invalidTrustStore) { try KnownHostsStore.readStore(file) }
    }

    @Test(arguments: [("ssh,ed25519", 32), ("ssh-ed25519", 65_536)])
    func pinsWithAnUnusableKeyFailAtRead(algorithm: String, keyBytes: Int) throws {
        let root = try TestSupport.makeDirectory(named: "unusable-pin")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let name = Data(algorithm.utf8)
        let blob = Data([0, 0, 0, UInt8(name.count)]) + name + Data(count: keyBytes)
        let file = root + "/kh"
        try "host.test \(algorithm) \(blob.base64EncodedString())\n".write(toFile: file, atomically: true, encoding: .utf8)
        #expect(throws: SSHError.invalidTrustStore) { try KnownHostsStore.readStore(file) }
    }

    @Test func trustLockMustBePrivateRegularFile() async throws {
        let root = try TestSupport.makeDirectory(named: "trust-lock")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let store = root + "/kh"
        let lock = store + ".lock"
        try #require(mkfifo(lock, 0o600) == 0)
        await #expect(throws: KnownHostsStore.failure) {
            try await KnownHostsStore.publish([], file: store)
        }
        #expect(!FileManager.default.fileExists(atPath: store))
        try #require(unlink(lock) == 0)
        try Data().write(to: URL(fileURLWithPath: lock))
        try #require(chmod(lock, 0o644) == 0)
        await #expect(throws: KnownHostsStore.failure) {
            try await KnownHostsStore.publish([], file: store)
        }
        #expect(!FileManager.default.fileExists(atPath: store))
    }

    @Test func rejectUnsafeRoot() throws {
        let root = try TestSupport.makeDirectory(named: "root")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let link = root + "/link"
        #expect(symlink(root, link) == 0)
        #expect(throws: SSHError.self) { try SSHRuntimeValidation.prepareSocketDirectory(link) }
        #expect(chmod(root, 0o755) == 0)
        #expect(throws: SSHError.self) { try SSHRuntimeValidation.prepareSocketDirectory(root) }
        #expect(!SSHRuntimeValidation.isPrivate(root))
    }

    @Test func privateBoundedLog() throws {
        let root = try TestSupport.makeDirectory(named: "log")
        defer { try? FileManager.default.removeItem(atPath: root) }
        SSHDebugLog.record(.failed, directory: root)
        let file = root + "/ssh-debug.log"
        var info = stat()
        #expect(lstat(file, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(truncate(file, 65536) == 0)
        SSHDebugLog.record(.connected, directory: root)
        #expect(lstat(file, &info) == 0)
        #expect(info.st_size == 65536)
    }

    @Test func localDenialIsRedacted() {
        let endpoint = SSHEndpoint(host: "localhost", username: "u")
        #expect(
            SSHFailureClassifier.classify(
                exitCode: 255, stderr: "open file secret: Permission denied", endpoint: endpoint)
                == .unknown(text: "SSH process failed"))
        #expect(!SSHCommandBuilder.checkOutputMatchesPid("unexpected number 42", pid: 42))
    }

    @Test func parentDeath() async throws {
        let root = try TestSupport.makeDirectory(named: "death")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let helper = try TestSupport.askpassPath()
        let script = """
            "$1" --supervise $$ /usr/bin/ssh-agent -D -a "$2/private" -t 30 < /dev/fd/3 > "$2/pid" 2>/dev/null &
            while [ ! -s "$2/pid" ] || [ ! -S "$2/private" ]; do :; done
            kill -KILL $$
            """
        let parent = try SpawnedProcess(
            path: "/bin/sh", arguments: ["-c", "exec 3<&0; " + script, "sh", helper, root],
            environment: nil, pipeStdout: false, pipeStderr: false, pipeStdin: true)
        defer { parent.kill() }
        let end = ContinuousClock.now + .seconds(5)
        while parent.isRunning, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!parent.isRunning)
        #expect(parent.child.pollExit() == 128 + SIGKILL)
        let pid = try Data(contentsOf: URL(fileURLWithPath: root + "/pid")).withUnsafeBytes {
            $0.loadUnaligned(as: pid_t.self)
        }
        try #require(pid > 1)
        while kill(pid, 0) == 0, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        withExtendedLifetime(parent) {}
    }

    @Test func simultaneousClose() async throws {
        let ctx = try makeContext()
        defer { ctx.cleanup() }
        let connection = try await makeTransport(ctx).connect(
            to: ctx.endpoint,
            credentials: [.privateKey(pem: ctx.keys.ed25519PEM, passphrase: nil)], jumpHosts: [],
            promptHandler: acceptHostKeys())
        let native = try #require(connection as? OpenSSHConnection)
        let marker = ctx.stateDirectory + "/active"
        let command = Task {
            try await connection.exec(
                "touch " + SSHRemoteCommand.quote(marker) + " && sleep 2", stdin: nil)
        }
        let end = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: marker), ContinuousClock.now < end {
            await Task.yield()
        }
        #expect(FileManager.default.fileExists(atPath: marker))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { await connection.close() }
                group.addTask {
                    if let shell = try? await connection.openShell(term: "xterm", cols: 80, rows: 24) {
                        await shell.close()
                    }
                }
            }
        }
        if case .success = await command.result { Issue.record("Close failed to cancel exec") }
        #expect(!FileManager.default.fileExists(atPath: native.paths.directory))
        #expect(try await TestSupport.processesReferencing(native.paths.directory).isEmpty)
        #expect(await waitForDisconnected(connection) == .disconnected(.closed))
    }

    @Test func closeDuringShellAdmission() async throws {
        let ctx = try makeContext()
        defer { ctx.cleanup() }
        let connection = try await makeTransport(ctx).connect(
            to: ctx.endpoint,
            credentials: [.privateKey(pem: ctx.keys.ed25519PEM, passphrase: nil)], jumpHosts: [],
            promptHandler: acceptHostKeys())
        let native = try #require(connection as? OpenSSHConnection)
        let control = try await native.openShell(term: "xterm", cols: 80, rows: 24)
        await control.close()
        let barrier = AsyncGate(capacity: 1)
        try await barrier.acquire()
        defer { barrier.release() }
        native.beforeShellLaunch = { try? await barrier.acquire() }
        let pending = Task { try await native.openShell(term: "xterm", cols: 80, rows: 24) }
        defer { pending.cancel() }
        let end = ContinuousClock.now + .seconds(5)
        while barrier.waitingCount == 0, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(barrier.waitingCount == 1)
        try #require(await SessionTests.within(5) { await native.close() } != nil)
        await #expect(throws: SSHError.cancelled) { try await pending.value }
        #expect(try await TestSupport.processesReferencing(native.paths.directory).isEmpty)
    }

    @Test func closeIsBoundedWhenAnOperationIgnoresCancellation() async throws {
        let ctx = try makeContext()
        defer { ctx.cleanup() }
        let connection = try await makeTransport(ctx).connect(
            to: ctx.endpoint,
            credentials: [.privateKey(pem: ctx.keys.ed25519PEM, passphrase: nil)], jumpHosts: [],
            promptHandler: acceptHostKeys())
        let native = try #require(connection as? OpenSSHConnection)
        native.closeDeadline = .seconds(1)
        let shell = try await native.openShell(term: "xterm", cols: 80, rows: 24)
        let master = try #require(native.master)
        let latch = Latch()
        defer { latch.open() }
        native.beforeShellLaunch = { await latch.wait() }
        let pending = Task { try await native.openShell(term: "xterm", cols: 80, rows: 24) }
        let end = ContinuousClock.now + .seconds(5)
        while latch.waiting == 0, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(latch.waiting == 1)
        try #require(await SessionTests.within(4) { await native.close() } != nil)
        #expect(await waitForDisconnected(connection, timeout: 2) == .disconnected(.closed))
        #expect(!master.isRunning)
        #expect(!FileManager.default.fileExists(atPath: native.paths.directory))
        #expect(try await TestSupport.processesReferencing(native.paths.directory).isEmpty)
        latch.open()
        _ = try? await pending.value
        withExtendedLifetime(shell) {}
    }

    @Test func longStateRootWithSpecialCharactersWorksEndToEnd() async throws {
        let askpass = try skipIfMissingAskpass()
        let keys = try SharedKeys.shared.get()
        let hop = try TestServer(authorizedKeys: [keys.protectedPub])
        try hop.start()
        defer { hop.stop() }
        let target = try TestServer(authorizedKeys: [keys.ed25519Pub])
        try target.start()
        defer { target.stop() }
        let base = try TestSupport.makeDirectory(named: "long")
        defer { try? FileManager.default.removeItem(atPath: base) }
        var component = "state with spaces %d %% ${HOME} $TMPDIR ~ "
        component += String(repeating: "x", count: 200 - base.utf8.count - 1 - component.utf8.count)
        let root = base + "/" + component
        try #require(root.utf8.count == 200)
        let user = ProcessInfo.processInfo.userName
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(stateDirectory: root, askpassPath: askpass))
        let prompts = LockedArray<SSHPrompt>()
        let connection = try await transport.connect(
            to: SSHEndpoint(host: "127.0.0.1", port: target.port, username: user),
            credentials: [.privateKey(pem: keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [SSHJumpHost(
                endpoint: SSHEndpoint(host: "127.0.0.1", port: hop.port, username: user),
                credentials: [.privateKey(pem: keys.protectedPEM, passphrase: nil)])],
            promptHandler: { prompt in
                prompts.append(prompt)
                if case .keyPassphrase = prompt { return .value(keys.passphrase) }
                return await acceptHostKeys()(prompt)
            })
        #expect(prompts.all.filter { if case .keyPassphrase = $0 { true } else { false } }.count == 1)
        #expect(try await connection.exec("echo routed", stdin: nil).stdoutText == "routed\n")
        let shell = try await connection.openShell(term: "xterm", cols: 80, rows: 24)
        try await shell.write(Data("echo $((6 * 7))x\n".utf8))
        var transcript = Data()
        await SessionTests.readUntil(
            shell, timeout: 10, predicate: { $0.contains("42x") }, transcript: &transcript)
        #expect(String(decoding: transcript, as: UTF8.self).contains("42x"))
        await shell.close()
        await connection.close()
        #expect(try KnownHostsStore.readStore(root + "/kh").count == 2)
        #expect(try await TestSupport.processesReferencing(root).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root).allSatisfy { $0.hasPrefix("kh") })
    }

    @Test func invalidPaths() async throws {
        for path in ["/bad\npath", "/bad\rpath", "/bad\0path"] {
            let config = OpenSSHConfiguration(stateDirectory: path, askpassPath: "/unused")
            await #expect(throws: SSHError.unknown(text: "Invalid SSH path")) {
                try await OpenSSHTransport(configuration: config).connect(
                    to: .init(host: "localhost", username: "u"),
                    credentials: [], jumpHosts: [], promptHandler: acceptHostKeys())
            }
        }
    }

    @Test func passwordNegotiation() async throws {
        let ctx = try makeContext()
        defer { ctx.cleanup() }
        let seen = LockedArray<SSHPrompt>()
        await #expect(throws: SSHError.authenticationFailed(endpoint: ctx.endpoint)) {
            try await makeTransport(ctx).connect(
                to: ctx.endpoint, credentials: [.password("invalid-test-password"), .none],
                jumpHosts: [], promptHandler: acceptHostKeys(seen: seen))
        }
        if !seen.all.contains(where: {
            if case .keyboardInteractive = $0 { return true }
            return false
        }) {
            print("PAM-disabled sshd offered no interactive challenge")
        }
        #expect(
            seen.all.contains {
                if case .passwordAttempt(let endpoint, _, _) = $0 { return endpoint == ctx.endpoint }
                return false
            })
    }

    @Test func publicKeyCanContinueToPassword() async throws {
        let keys = try SharedKeys.shared.get()
        let server = try TestServer(
            authorizedKeys: [keys.ed25519Pub], authenticationMethods: "publickey,password")
        defer { server.stop() }
        try server.start()
        let state = try TestSupport.makeDirectory(named: "mfa")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let endpoint = SSHEndpoint(host: "127.0.0.1", port: server.port, username: NSUserName())
        let transport = OpenSSHTransport(configuration: .init(
            stateDirectory: state, askpassPath: try TestSupport.askpassPath()))
        let seen = LockedArray<SSHPrompt>()
        await #expect(throws: SSHError.authenticationFailed(endpoint: endpoint)) {
            try await transport.connect(
                to: endpoint, credentials: [
                    .privateKeyWithAdditionalAuthentication(
                        pem: keys.ed25519PEM, passphrase: nil, authentication: .password(nil))
                ], jumpHosts: [], promptHandler: acceptHostKeys(seen: seen))
        }
        #expect(seen.all.filter {
            if case .passwordAttempt(let actual, _, _) = $0 { return actual == endpoint }
            return false
        }.count == 1)
        #expect(try KnownHostsStore.readStore(state + "/kh").count == 1)
    }

    private func storedFingerprints(_ file: String) async throws -> [String] {
        let result = try await ProcessRunner.run(path: "/usr/bin/ssh-keygen", arguments: ["-l", "-f", file])
        return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").compactMap {
            $0.split(separator: " ").dropFirst().first.map(String.init)
        }
    }
}

/// Suspends waiters, ignoring cancellation, until opened.
final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var waiting: Int { lock.withLock { waiters.count } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let proceed = lock.withLock {
                if !isOpen { waiters.append(continuation) }
                return isOpen
            }
            if proceed { continuation.resume() }
        }
    }

    func open() {
        let pending = lock.withLock {
            isOpen = true
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in pending { waiter.resume() }
    }
}
