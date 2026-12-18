import Foundation

public struct OpenSSHConfiguration: Sendable {
    public var sshDirectory: String
    public var stateDirectory: String
    public var askpassPath: String
    public var systemAgentSocket: String?
    public var masterTimeout: TimeInterval
    /// Maximum time in seconds to wait for a prompt reply.
    public var promptTimeout: TimeInterval
    /// Bytes exec may buffer across stdout and stderr together. Exceeding it
    /// fails the exec. Nil uses the default 64 MiB limit.
    public var execOutputLimit: Int?
    var effectiveExecOutputLimit: Int { execOutputLimit ?? 64 * 1024 * 1024 }
    /// Default deadline for exec when the caller passes no timeout.
    public var execTimeout: TimeInterval
    /// Execs one connection runs at once. Further execs wait in arrival order.
    public var maxConcurrentExecs: Int
    /// Maximum queued execs per connection. Zero disables queuing.
    public var maxQueuedExecs: Int

    public init(
        sshDirectory: String = "/usr/bin",
        stateDirectory: String,
        askpassPath: String,
        systemAgentSocket: String? = nil,
        masterTimeout: TimeInterval = 30,
        promptTimeout: TimeInterval = 300,
        execOutputLimit: Int? = 64 * 1024 * 1024,
        execTimeout: TimeInterval = 60,
        maxConcurrentExecs: Int = 8,
        maxQueuedExecs: Int = 64
    ) {
        self.sshDirectory = sshDirectory
        self.stateDirectory = stateDirectory
        self.askpassPath = askpassPath
        self.systemAgentSocket = systemAgentSocket
        self.masterTimeout = masterTimeout
        self.promptTimeout = promptTimeout
        self.execOutputLimit = execOutputLimit
        self.execTimeout = execTimeout
        self.maxConcurrentExecs = maxConcurrentExecs
        self.maxQueuedExecs = maxQueuedExecs
    }

    var sshPath: String { sshDirectory + "/ssh" }
    var keygenPath: String { sshDirectory + "/ssh-keygen" }
    var agentPath: String { sshDirectory + "/ssh-agent" }
    var addPath: String { sshDirectory + "/ssh-add" }
}

extension SSHCredential {
    /// True when the credential carries a configured password the server can reject.
    var spendsPassword: Bool {
        switch self {
        case .password: true
        case .agentWithAdditionalAuthentication(.password(let secret)),
            .privateKeyWithAdditionalAuthentication(_, _, .password(let secret)):
            secret != nil
        default: false
        }
    }

    var usesPrivateKey: Bool {
        switch self {
        case .privateKey, .privateKeyWithAdditionalAuthentication: true
        default: false
        }
    }
}

public struct OpenSSHTransport: SSHTransport {
    /// Receives connect transitions, including failure before a connection is returned.
    public var progress: (@Sendable (SSHConnectionState) -> Void)?
    public let configuration: OpenSSHConfiguration

    public init(configuration: OpenSSHConfiguration) {
        self.configuration = configuration
    }

    public func connect(
        to endpoint: SSHEndpoint,
        credentials: [SSHCredential],
        jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler,
        onProgress: @escaping @Sendable (SSHConnectionState) -> Void
    ) async throws -> any SSHConnection {
        var transport = self
        transport.progress = { [progress] state in
            progress?(state)
            onProgress(state)
        }
        return try await transport.connect(
            to: endpoint, credentials: credentials, jumpHosts: jumpHosts, promptHandler: promptHandler)
    }

    public func connect(
        to endpoint: SSHEndpoint,
        credentials: [SSHCredential],
        jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler
    ) async throws -> any SSHConnection {
        let connection = OpenSSHConnection(configuration: configuration, endpoint: endpoint)
        func emit(_ state: SSHConnectionState) {
            connection.emit(state)
            progress?(state)
        }
        emit(.connecting)
        do {
            try Task.checkCancellation()
            let route = jumpHosts + [SSHJumpHost(endpoint: endpoint, credentials: credentials)]
            for hop in route { try SSHInputValidation.validate(hop.endpoint) }
            for path in [
                configuration.stateDirectory, configuration.sshDirectory, configuration.askpassPath,
                configuration.systemAgentSocket,
            ].compactMap({ $0 }) {
                guard path.hasPrefix("/"), !path.utf8.contains(0),
                    !path.contains(where: { $0.isNewline })
                else {
                    throw SSHError.unknown(text: "Invalid SSH path")
                }
            }
            guard configuration.effectiveExecOutputLimit > 0, configuration.maxConcurrentExecs > 0,
                configuration.maxQueuedExecs >= 0,
                [configuration.promptTimeout, configuration.masterTimeout, configuration.execTimeout]
                    .allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 86400 })
            else {
                throw SSHError.unknown(text: "Invalid SSH configuration")
            }
            var tools = [configuration.sshPath, configuration.keygenPath, configuration.askpassPath]
            if route.contains(where: { $0.credentials.contains(where: \.usesPrivateKey) }) {
                tools += [configuration.agentPath, configuration.addPath]
            }
            for tool in tools where access(tool, X_OK) != 0 {
                throw SSHError.missingTool(path: tool)
            }
            try SSHRuntimeValidation.prepareSocketDirectory(configuration.stateDirectory)
            SSHStaleSweep.sweep(stateDirectory: configuration.stateDirectory)
            let (paths, lease) = try RuntimeLease.reserve {
                SSHConnectionPaths.make(stateDirectory: configuration.stateDirectory, endpoint: endpoint)
            }
            connection.paths = paths
            connection.lease = lease
            let base = SSHCommandBuilder.baseEnvironment(
                home: configuration.stateDirectory, sshDirectory: configuration.sshDirectory)
            connection.baseEnvironment = base
            // Slaves reach the server through the control socket, never through
            // this block: ProxyCommand fails when the socket is gone. The block
            // names the real endpoint so a slave diagnostic that reaches the
            // user says which host it meant.
            let slave = SSHHostBlock(
                alias: "target", hostName: KnownHostsStore.normalized(endpoint.host),
                port: endpoint.port, user: endpoint.username,
                identityAgent: nil, identitiesOnly: true, preferredAuthentications: nil, proxyJump: nil,
                strictHostKeys: true, slave: true)
            try SSHConfigBuilder.config(hosts: [slave], knownHosts: "/dev/null")
            .write(toFile: paths.slaveConfigFile, atomically: true, encoding: .utf8)
            let store = try KnownHostsStore.readStore(paths.knownHosts)
            var updates: [KnownHostsStore.Update] = []
            var previous: String?
            emit(.authenticating)
            for (index, hop) in route.enumerated() {
                emit(.authenticatingHop(SSHHopProgress(index: index, count: route.count, endpoint: hop.endpoint)))
                let socket =
                    index == route.count - 1 ? SSHConnectionPaths.controlSocketName : String(index, radix: 10)
                var attempt = Hop(
                    configuration: configuration, paths: paths, lease: lease, base: base,
                    endpoint: hop.endpoint, index: index, socket: socket, previous: previous,
                    jump: index > 0 ? route[index - 1].endpoint : nil,
                    handler: promptHandler)
                let pin = try await attempt.discover(store: store)
                attempt.pin = pin
                updates.append(pin)
                let master = try await attempt.authenticate(hop.credentials)
                connection.masters.append(master)
                previous = socket
            }
            try Task.checkCancellation()
            try await KnownHostsStore.publish(updates, file: paths.knownHosts) {
                connection.finishConnect()
            }
            SSHDebugLog.record(.connected)
            emit(.connected)
            return connection
        } catch {
            let failure: SSHError =
                Task.isCancelled || error is CancellationError
                ? .cancelled
                : (error as? SSHError
                    ?? (error as? SSHValidationError)?.sshError
                    ?? .unknown(text: "SSH connection failed"))
            SSHDebugLog.record(failure == .cancelled ? .cancelled : .failed)
            emit(.disconnected(failure == .cancelled ? .cancelled : .lost(failure)))
            await connection.discard()
            throw failure
        }
    }
}

private struct Hop: Sendable {
    let configuration: OpenSSHConfiguration
    let paths: SSHConnectionPaths
    let lease: RuntimeLease
    let base: [String: String]
    let endpoint: SSHEndpoint
    let index: Int
    /// Names relative to the connection directory.
    let socket: String
    let previous: String?
    /// The endpoint behind `previous`.
    let jump: SSHEndpoint?
    let handler: SSHPromptHandler
    var pin: KnownHostsStore.Update?

    var host: String { KnownHostsStore.normalized(endpoint.host) }
    var supervision: ChildSupervision { ChildSupervision(helper: configuration.askpassPath, lease: lease) }
    var snapshot: String { socket + ".pin" }
    var config: String { socket + ".cfg" }
    func file(_ name: String) -> String { paths.path(name) }

    func render(method: String, agent: String? = nil, discovery: Bool = false) throws {
        let block = SSHHostBlock(
            alias: "target", hostName: host, port: endpoint.port, user: endpoint.username,
            identityAgent: agent == nil ? "none" : "SSH_AUTH_SOCK", identitiesOnly: agent == nil,
            preferredAuthentications: method, proxyJump: nil,
            strictHostKeys: true)
        var text = SSHConfigBuilder.config(hosts: [block], knownHosts: snapshot)
        if let previous {
            let forward = [
                configuration.sshPath, "-F", SSHConnectionPaths.slaveConfigName, "-S", previous, "-W",
                "[\(host)]:\(endpoint.port)", "--", "target",
            ]
            let proxy = "/usr/bin/env -i " + SSHRemoteCommand.quote(configuration.askpassPath)
                + " --supervise-io \"$PPID\" " + forward.map(SSHRemoteCommand.quote).joined(separator: " ")
            text += "  ProxyCommand " + proxy.replacingOccurrences(of: "%", with: "%%") + "\n"
        }
        if discovery {
            // KnownHostsCommand expands `${}` and `%`, so the helper path
            // reaches it only through the environment.
            text += "  BatchMode yes\n"
            text += "  KnownHostsCommand /bin/sh -c 'exec \"$TERMOS_HELPER\" --candidate \"$@\"' sh %I %t %K\n"
        }
        try text.write(toFile: file(config), atomically: true, encoding: .utf8)
    }

    func discover(store: [String]) async throws -> KnownHostsStore.Update {
        let name = KnownHostsStore.canonicalHost(host: host, port: endpoint.port)
        let old = try store.filter { try KnownHostsStore.matches($0, host: name) }
        try (old.joined(separator: "\n") + "\n").write(toFile: file(snapshot), atomically: true, encoding: .utf8)
        try render(method: "none", discovery: true)
        var environment = base
        let candidate = file(socket + ".candidate")
        environment["TERMOS_CANDIDATE"] = candidate
        environment["TERMOS_HELPER"] = configuration.askpassPath
        let probe = try await ProcessRunner.run(
            path: configuration.sshPath,
            arguments: ["-F", config, "-n", "--", "target", "true"], environment: environment,
            timeout: configuration.masterTimeout, outputLimit: 65536, supervision: supervision)
        guard let key = try? String(contentsOfFile: candidate, encoding: .utf8),
            key.split(separator: " ").count == 2, !key.contains(where: { $0.isNewline })
        else {
            throw SSHFailureClassifier.classify(
                exitCode: probe.exitCode, stderr: String(decoding: probe.stderr, as: UTF8.self),
                endpoint: endpoint, jump: jump) ?? SSHError.hostKeyRejected(endpoint: endpoint)
        }
        let algorithm = KnownHostsStore.fields(key)[0]
        let priorPins = old.filter { KnownHostsStore.fields($0)[1] == algorithm }
        let matching = priorPins.first {
            KnownHostsStore.fields($0).dropFirst().prefix(2).joined(separator: " ") == key
        }
        if matching == nil {
            let (kind, fingerprint) = try await KnownHostsStore.fingerprint(
                key, keygen: configuration.keygenPath, env: base, supervision: supervision)
            let prompt: SSHPrompt
            if let first = priorPins.first ?? old.first {
                let (_, prior) = try await KnownHostsStore.fingerprint(
                    first, keygen: configuration.keygenPath, env: base, supervision: supervision)
                prompt = .hostKeyChanged(
                    endpoint: endpoint, keyType: kind, oldFingerprint: prior, newFingerprint: fingerprint
                )
            } else {
                prompt = .hostKeyUnknown(endpoint: endpoint, keyType: kind, fingerprint: fingerprint)
            }
            let (stream, continuation) = AsyncStream.makeStream(
                of: SSHPromptResponse.self, bufferingPolicy: .bufferingOldest(1))
            let reply = Task { [handler] in
                let decision = await handler(prompt)
                if case .accept = decision { continuation.yield(.accept) }
                continuation.finish()
            }
            let timer = Task {
                try await Task.sleep(for: .seconds(configuration.promptTimeout))
                continuation.finish()
            }
            defer {
                timer.cancel()
                reply.cancel()
                continuation.finish()
            }
            var iterator = stream.makeAsyncIterator()
            let answer = await iterator.next()
            try Task.checkCancellation()
            guard case .accept = answer else {
                throw old.isEmpty
                    ? SSHError.hostKeyRejected(endpoint: endpoint)
                    : SSHError.hostKeyChanged(endpoint: endpoint)
            }
        }
        let field =
            old.compactMap { $0.split(whereSeparator: { $0.isWhitespace }).first }.first {
                $0.hasPrefix("|1|")
            }.map(String.init) ?? name
        let line = matching ?? (field + " " + key)
        try (line + "\n").write(toFile: file(snapshot), atomically: true, encoding: .utf8)
        let update = KnownHostsStore.Update(host: name, previous: priorPins, candidate: line)
        // A key the user accepted is kept even when authentication fails
        // later, so the next attempt does not ask about it again.
        if matching == nil { try await KnownHostsStore.publish([update], file: paths.knownHosts) }
        return update
    }

    func authenticate(_ credentials: [SSHCredential]) async throws -> SupervisedChild {
        let choices = credentials.isEmpty ? [SSHCredential.none] : credentials
        var refusals: [SSHError] = []
        // Passwords an earlier credential already spent on this hop. A prompt
        // after their rejection must not read as a first request.
        var spentPasswords = 0
        for (index, credential) in choices.enumerated() {
            try Task.checkCancellation()
            let last = index == choices.count - 1
            do {
                switch credential {
                case .agent:
                    return try await publicKey(agent: try systemAgent(), last: last, spentPasswords: spentPasswords)
                case .agentWithAdditionalAuthentication(let authentication):
                    return try await publicKey(
                        agent: try systemAgent(), additional: authentication, last: last,
                        spentPasswords: spentPasswords)
                case .none:
                    do {
                        return try await master(method: "keyboard-interactive")
                    } catch let error as SSHError where error.isCredentialRefusal {
                        return try await master(method: "password", spentPasswords: spentPasswords)
                    }
                case .password(let secret):
                    return try await master(
                        method: "password", password: secret, last: last, spentPasswords: spentPasswords)
                case .keyboardInteractive:
                    return try await master(method: "keyboard-interactive")
                case .privateKey(let pem, let passphrase):
                    return try await privateKey(
                        pem, passphrase: passphrase, credential: index, last: last,
                        spentPasswords: spentPasswords)
                case .privateKeyWithAdditionalAuthentication(let pem, let passphrase, let authentication):
                    return try await privateKey(
                        pem, passphrase: passphrase, additional: authentication, credential: index, last: last,
                        spentPasswords: spentPasswords)
                }
            } catch let error as SSHError where error.isCredentialRefusal {
                try Task.checkCancellation()
                refusals.append(error)
                if credential.spendsPassword { spentPasswords += 1 }
            }
        }
        // A specific reason stands only when it explains every refusal.
        if let first = refusals.first, refusals.allSatisfy({ $0.code == first.code }) { throw first }
        throw SSHError.authenticationFailed(endpoint: endpoint)
    }

    private func systemAgent() throws -> String {
        guard let agent = configuration.systemAgentSocket
            ?? ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !agent.isEmpty
        else { throw SSHError.agentUnavailable }
        guard agent.hasPrefix("/"), !agent.utf8.contains(0),
            !agent.contains(where: { $0.isNewline })
        else { throw SSHError.unknown(text: "Invalid SSH socket path") }
        var info = stat()
        guard stat(agent, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else {
            throw SSHError.agentUnavailable
        }
        return agent
    }

    private func publicKey(
        agent: String, additional: SSHAdditionalAuthentication? = nil, last: Bool, spentPasswords: Int = 0
    ) async throws -> SupervisedChild {
        switch additional {
        case .none:
            try await master(method: "publickey", agent: agent)
        case .password(let password):
            try await master(
                method: "publickey,password", agent: agent, password: password, last: last,
                spentPasswords: spentPasswords)
        case .keyboardInteractive:
            try await master(method: "publickey,keyboard-interactive", agent: agent)
        }
    }

    private func privateKey(
        _ pem: String, passphrase: String?, additional: SSHAdditionalAuthentication? = nil, credential: Int,
        last: Bool, spentPasswords: Int = 0
    ) async throws -> SupervisedChild {
        let agent = SSHConnectionPaths.agentSocketName(tag: UUID().uuidString.prefix(8).description)
        let service = try await SupervisedChild.launch(
            helper: configuration.askpassPath,
            argv: [configuration.agentPath, "-D", "-a", agent, "-t", "300"],
            environment: base, lease: lease)
        defer { unlink(file(agent)) }
        do {
            let end = ContinuousClock.now + .seconds(5)
            while !FileManager.default.fileExists(atPath: file(agent)) {
                guard service.isRunning, ContinuousClock.now < end else {
                    throw SSHError.keyLoadFailed(.agentFailed)
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let key = KeyPrompt(
                endpoint: endpoint, hop: index, credential: credential, fingerprint: KeyFingerprint.of(pem: pem))
            try await load(pem, passphrase: passphrase, agent: agent, key: key)
            let child = try await publicKey(
                agent: agent, additional: additional, last: last, spentPasswords: spentPasswords)
            await service.stop()
            return child
        } catch {
            await service.stop()
            throw error
        }
    }

    func channel(_ phase: PromptPhase?, interactive: Bool = false) throws -> (
        AskPassServer, [String: String]
    ) {
        guard let pin else { throw SSHError.invalidTrustStore }
        let token = UUID().uuidString
        let store = paths.knownHosts
        let server = AskPassServer(
            lease: lease, interactive: interactive, token: token,
            answerTimeout: .milliseconds(Int(configuration.promptTimeout * 1000)),
            authorize: { send in try await KnownHostsStore.authorize(pin, file: store, send) }
        ) { [handler] _, text in
            await phase?.answer(text, handler: handler)
        }
        try server.start()
        var env = SSHCommandBuilder.askpassEnvironment(
            base: base, askpassPath: configuration.askpassPath, socketPath: server.clientPath)
        env["TERMOS_ASKPASS_TOKEN"] = token
        env["TERMOS_LISTENER"] = String(getpid())
        env["TERMOS_REPLY_TIMEOUT"] = String(UInt32(configuration.promptTimeout.rounded(.up)) + 5)
        return (server, env)
    }

    /// Loads the key into the private agent. Every failure here is local and
    /// typed, so it never advances to the next credential.
    func load(_ pem: String, passphrase: String?, agent: String, key: KeyPrompt) async throws {
        let state = KeyLoadState()
        let (server, original) = try channel(.addKey(passphrase, state, key))
        var env = original
        env["SSH_AUTH_SOCK"] = agent
        let peer = server
        let addPath = configuration.addPath
        let helper = configuration.askpassPath
        let result: CompletedProcess
        do {
            result = try await ProcessRunner.run(
                path: addPath, arguments: ["-q", "-t", "300", "-"],
                environment: env, stdin: Data(pem.utf8), timeout: configuration.promptTimeout + 10,
                supervision: supervision,
                started: { peer.bindChild($0, helper: helper, supervisedExecutable: addPath) })
            await server.finish()
        } catch {
            await server.finish()
            try Task.checkCancellation()
            if let failure = server.authorizationFailure { throw failure }
            if server.promptTimedOut { throw SSHError.keyLoadFailed(.timedOut) }
            if (error as? ProcessRunnerError) == .timedOut {
                throw SSHError.keyLoadFailed(.timedOut)
            }
            throw SSHError.keyLoadFailed(.agentFailed)
        }
        if let failure = server.authorizationFailure { throw failure }
        if server.promptTimedOut { throw SSHError.keyLoadFailed(.timedOut) }
        let outcome = state.outcome
        switch result.exitCode {
        case 0: return
        case 2, 125...255: throw SSHError.keyLoadFailed(.agentFailed)
        case _ where outcome.declined: throw SSHError.keyLoadFailed(.passphraseDeclined)
        // ssh-add asks for a passphrase only after parsing the key.
        case _ where outcome.answered: throw SSHError.keyLoadFailed(.wrongPassphrase)
        default: throw SSHError.keyLoadFailed(.unreadableKey)
        }
    }

    /// `last` marks the hop's last credential: after a configured password
    /// is rejected, the prompt handler may answer instead. `spentPasswords`
    /// counts configured passwords earlier credentials of this hop spent.
    func master(
        method: String, agent: String? = nil, password: String? = nil, last: Bool = true,
        spentPasswords: Int = 0
    ) async throws -> SupervisedChild {
        try Task.checkCancellation()
        try render(method: method, agent: agent)
        let phase: PromptPhase? =
            switch method.split(separator: ",").last {
            case "password": .password(
                endpoint, hop: index, password, askAfterSecret: last,
                AnswerState(startingAt: spentPasswords))
            case "keyboard-interactive": .interactive(endpoint, hop: index, ChallengeCounter(), AnswerState())
            default: nil
            }
        let (server, channelEnvironment) = try channel(phase, interactive: phase?.answers != nil)
        var env = channelEnvironment
        if let agent { env["SSH_AUTH_SOCK"] = agent }
        var running: SupervisedChild?
        do {
            guard let pin else { throw SSHError.invalidTrustStore }
            let argv = SSHCommandBuilder.masterArguments(
                sshPath: configuration.sshPath, configFile: config, controlSocket: socket, alias: "target")
            let proc = try await KnownHostsStore.authorize(pin, file: paths.knownHosts) {
                try await SupervisedChild.launch(
                    helper: configuration.askpassPath, argv: argv, environment: env, lease: lease)
            }
            running = proc
            server.bindChild(proc.pid, helper: configuration.askpassPath)
            let started = ContinuousClock.now
            while proc.isRunning {
                try Task.checkCancellation()
                if let failure = server.authorizationFailure { throw failure }
                if phase?.answers?.gaveUp == true { throw SSHError.authenticationFailed(endpoint: endpoint) }
                let now = ContinuousClock.now
                let budget = Duration.seconds(configuration.masterTimeout)
                let remaining = (budget - started.duration(to: now) + server.promptTime(at: now)).components
                let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
                guard !server.promptTimedOut, seconds > 0 else {
                    throw SSHError.timedOut(endpoint: endpoint)
                }
                if FileManager.default.fileExists(atPath: file(socket)) {
                    let result = try await ProcessRunner.run(
                        path: configuration.sshPath,
                        arguments: SSHCommandBuilder.checkArguments(
                            sshPath: configuration.sshPath,
                            configFile: SSHConnectionPaths.slaveConfigName, controlSocket: socket,
                            alias: "target"),
                        environment: base, timeout: min(5, seconds), supervision: supervision)
                    if result.exitCode == 0,
                        SSHCommandBuilder.checkOutputMatchesPid(
                            String(decoding: result.stdout + result.stderr, as: UTF8.self), pid: proc.pid
                        )
                    {
                        await server.finish()
                        proc.discardDiagnostics()
                        return proc
                    }
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            await proc.stop()
            running = nil
            if let failure = server.authorizationFailure { throw failure }
            if server.promptTimedOut { throw SSHError.timedOut(endpoint: endpoint) }
            throw SSHFailureClassifier.classify(
                exitCode: 255, stderr: proc.stderrText, endpoint: endpoint, jump: jump,
                methods: method.split(separator: ",").map(String.init)) ?? SSHError.connectionLost
        } catch {
            await server.finish()
            await running?.stop()
            try Task.checkCancellation()
            throw error
        }
    }
}

extension SSHError {
    /// The server refused a credential, so the next credential may succeed.
    var isCredentialRefusal: Bool {
        switch self {
        case .authenticationFailed, .tooManyAuthenticationFailures, .authenticationMethodsUnsupported: true
        default: false
        }
    }
}
