import Foundation

public struct OpenSSHConfiguration: Sendable {
    public var sshDirectory: String
    public var stateDirectory: String
    public var askpassPath: String
    public var systemAgentSocket: String?
    public var masterTimeout: TimeInterval

    public init(
        sshDirectory: String = "/usr/bin",
        stateDirectory: String,
        askpassPath: String,
        systemAgentSocket: String? = nil,
        masterTimeout: TimeInterval = 30
    ) {
        self.sshDirectory = sshDirectory
        self.stateDirectory = stateDirectory
        self.askpassPath = askpassPath
        self.systemAgentSocket = systemAgentSocket
        self.masterTimeout = masterTimeout
    }

    var sshPath: String { sshDirectory + "/ssh" }
    var keygenPath: String { sshDirectory + "/ssh-keygen" }
    var keyscanPath: String { sshDirectory + "/ssh-keyscan" }
    var agentPath: String { sshDirectory + "/ssh-agent" }
    var addPath: String { sshDirectory + "/ssh-add" }
}

public struct OpenSSHTransport: SSHTransport {
    public let configuration: OpenSSHConfiguration

    public init(configuration: OpenSSHConfiguration) {
        self.configuration = configuration
    }

    public func connect(
        to endpoint: SSHEndpoint,
        credentials: [SSHCredential],
        jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler
    ) async throws -> any SSHConnection {
        let attempt = ConnectionAttempt(
            configuration: configuration,
            endpoint: endpoint,
            credentials: credentials.isEmpty ? [.none] : credentials,
            jumpHosts: jumpHosts,
            promptHandler: promptHandler)
        do {
            return try await attempt.run()
        } catch is CancellationError {
            throw SSHError.cancelled
        }
    }
}

private final class ResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var response: SSHPromptResponse?

    func set(_ response: SSHPromptResponse) {
        lock.withLock { self.response = response }
    }

    func get() -> SSHPromptResponse? {
        lock.withLock { response }
    }
}

private enum TargetAuth {
    case password
    case keySocket(String)
    case noAuth
}

private final class ConnectionAttempt: @unchecked Sendable {
    private let configuration: OpenSSHConfiguration
    private let endpoint: SSHEndpoint
    private let credentials: [SSHCredential]
    private let jumpHosts: [SSHJumpHost]
    private let promptHandler: SSHPromptHandler
    private let lock = NSLock()

    private var storedPasswords: [String: String] = [:]
    private var usedStoredPasswords: Set<String> = []
    private var passwordPromptSeen = false
    private var handlerPasswordConsulted = false
    private var forceHandlerPassword = false
    private var passphraseContext: String?
    private var handlerPassphraseConsulted = false
    private var pendingHostKey: (endpoint: SSHEndpoint, changed: Bool)?
    private var acceptedHostKey: (keyType: String, fingerprint: String)?
    private var knownFingerprints: [String: (keyType: String, fingerprint: String)] = [:]

    init(
        configuration: OpenSSHConfiguration,
        endpoint: SSHEndpoint,
        credentials: [SSHCredential],
        jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler
    ) {
        self.configuration = configuration
        self.endpoint = endpoint
        self.credentials = credentials
        self.jumpHosts = jumpHosts
        self.promptHandler = promptHandler
    }

    func run() async throws -> OpenSSHConnection {
        try Task.checkCancellation()
        let connection = OpenSSHConnection(configuration: configuration, endpoint: endpoint)
        do {
            try await prepare(connection: connection)
            connection.emit(.connecting)
            var lastError: SSHError = .authenticationFailed(endpoint: endpoint)
            var sawAuthFailure = false
            for (index, credential) in credentials.enumerated() {
                try Task.checkCancellation()
                if index == 0 {
                    connection.emit(.authenticating)
                }
                do {
                    try await runCredential(credential, index: index, connection: connection)
                    try await ensureKnownHostsEntry(connection: connection)
                    connection.emit(.connected)
                    connection.finishConnect()
                    return connection
                } catch let error as SSHError {
                    if case .authenticationFailed = error {
                        sawAuthFailure = true
                        lastError = error
                        continue
                    }
                    if case .unknown = error {
                        lastError = error
                        continue
                    }
                    connection.emit(.disconnected(.lost(error)))
                    connection.discard()
                    throw error
                }
            }
            let terminal: SSHError =
                sawAuthFailure ? .authenticationFailed(endpoint: endpoint) : lastError
            connection.emit(.disconnected(.lost(terminal)))
            connection.discard()
            throw terminal
        } catch {
            if error is CancellationError {
                connection.emit(.disconnected(.cancelled))
                connection.discard()
                throw SSHError.cancelled
            }
            throw error
        }
    }

    private func prepare(connection: OpenSSHConnection) async throws {
        let paths = connection.paths
        try FileManager.default.createDirectory(
            atPath: paths.directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        if !FileManager.default.fileExists(atPath: paths.knownHosts) {
            try Data().write(to: URL(fileURLWithPath: paths.knownHosts), options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: paths.knownHosts)
        }
        if !FileManager.default.fileExists(atPath: paths.globalKnownHosts) {
            try Data().write(to: URL(fileURLWithPath: paths.globalKnownHosts), options: [.atomic])
        }
        let server = AskPassServer(socketPath: paths.askpassSocket) { [weak self] _, text in
            self?.decide(text: text)
        }
        try server.start()
        connection.server = server
        let base = SSHCommandBuilder.baseEnvironment(
            home: configuration.stateDirectory, sshDirectory: configuration.sshDirectory)
        connection.baseEnvironment = base
        connection.askpassEnvironment = SSHCommandBuilder.askpassEnvironment(
            base: base, askpassPath: configuration.askpassPath, socketPath: paths.askpassSocket)
        try await snapshotKnownFingerprints(environment: base)
    }

    private func snapshotKnownFingerprints(environment: [String: String]) async throws {
        for hop in jumpHosts.map(\.endpoint) + [endpoint] {
            let entries = try await KnownHostsStore.findEntries(
                host: hop.host, port: hop.port, file: knownHostsFile(),
                keygenPath: configuration.keygenPath, environment: environment)
            guard let first = entries.first else { continue }
            if let parsed = try await KnownHostsStore.fingerprint(
                entryLine: first, keygenPath: configuration.keygenPath, environment: environment)
            {
                lock.withLock {
                    knownFingerprints[fingerprintKey(host: hop.host, port: hop.port)] = parsed
                }
            }
        }
    }

    private func knownHostsFile() -> String {
        (configuration.stateDirectory as NSString).appendingPathComponent("known_hosts")
    }

    private func fingerprintKey(host: String, port: Int) -> String {
        "\(host):\(port)"
    }

    private func passwordKey(user: String, host: String) -> String {
        "\(user)@\(host)"
    }

    private func runCredential(
        _ credential: SSHCredential, index: Int, connection: OpenSSHConnection
    ) async throws {
        switch credential {
        case .password(let password):
            lock.withLock {
                storedPasswords[passwordKey(user: endpoint.username, host: endpoint.host)] =
                    password
                forceHandlerPassword = false
                passwordPromptSeen = false
                handlerPasswordConsulted = false
            }
            let blocks = try await buildBlocks(
                connection: connection, target: .password, agent: nil)
            do {
                try await runMaster(connection: connection, blocks: blocks)
            } catch let error as SSHError {
                guard case .authenticationFailed = error,
                    lock.withLock({ passwordPromptSeen && !handlerPasswordConsulted })
                else {
                    throw error
                }
                lock.withLock { forceHandlerPassword = true }
                try await runMaster(connection: connection, blocks: blocks)
            }
        case .privateKey(let pem, let passphrase):
            let manager = AgentManager(
                socketPath: connection.paths.agentSocket(index: index),
                agentPath: configuration.agentPath,
                addPath: configuration.addPath)
            connection.addAgent(manager)
            try manager.start(environment: connection.baseEnvironment)
            try await loadKey(
                agent: manager, pem: pem, stored: passphrase, description: "private key",
                environment: connection.askpassEnvironment)
            let blocks = try await buildBlocks(
                connection: connection,
                target: .keySocket(connection.paths.agentSocket(index: index)),
                agent: manager)
            try await runMaster(connection: connection, blocks: blocks)
        case .agent:
            guard let socket = systemAgentSocket() else {
                throw SSHError.authenticationFailed(endpoint: endpoint)
            }
            let blocks = try await buildBlocks(
                connection: connection, target: .keySocket(socket), agent: nil)
            try await runMaster(connection: connection, blocks: blocks)
        case .none:
            let blocks = try await buildBlocks(
                connection: connection, target: .noAuth, agent: nil)
            try await runMaster(connection: connection, blocks: blocks)
        }
    }

    private func buildBlocks(
        connection: OpenSSHConnection, target: TargetAuth, agent: AgentManager?
    ) async throws -> [SSHHostBlock] {
        var blocks: [SSHHostBlock] = []
        for (index, hop) in jumpHosts.enumerated() {
            let previous = index == 0 ? nil : "jh-\(index - 1)"
            let credential = hop.credentials.first ?? .none
            switch credential {
            case .none:
                blocks.append(
                    SSHHostBlock(
                        alias: "jh-\(index)", hostName: hop.endpoint.host, port: hop.endpoint.port,
                        user: hop.endpoint.username, identityAgent: nil, identitiesOnly: true,
                        preferredAuthentications: "publickey", proxyJump: previous,
                        batchMode: false))
            case .agent:
                guard let socket = systemAgentSocket() else {
                    throw SSHError.authenticationFailed(endpoint: hop.endpoint)
                }
                blocks.append(
                    SSHHostBlock(
                        alias: "jh-\(index)", hostName: hop.endpoint.host, port: hop.endpoint.port,
                        user: hop.endpoint.username, identityAgent: socket,
                        identitiesOnly: false, preferredAuthentications: "publickey",
                        proxyJump: previous, batchMode: false))
            case .password(let password):
                lock.withLock {
                    storedPasswords[
                        passwordKey(user: hop.endpoint.username, host: hop.endpoint.host)] = password
                }
                blocks.append(
                    SSHHostBlock(
                        alias: "jh-\(index)", hostName: hop.endpoint.host, port: hop.endpoint.port,
                        user: hop.endpoint.username, identityAgent: nil, identitiesOnly: true,
                        preferredAuthentications: "password", proxyJump: previous,
                        batchMode: false))
            case .privateKey(let pem, let passphrase):
                guard let agent, agent.isRunning else {
                    throw SSHError.authenticationFailed(endpoint: hop.endpoint)
                }
                try await loadKey(
                    agent: agent, pem: pem, stored: passphrase,
                    description:
                        "private key (\(hop.endpoint.username)@\(hop.endpoint.host))",
                    environment: connection.askpassEnvironment)
                blocks.append(
                    SSHHostBlock(
                        alias: "jh-\(index)", hostName: hop.endpoint.host, port: hop.endpoint.port,
                        user: hop.endpoint.username,
                        identityAgent: agent.socketPath,
                        identitiesOnly: false, preferredAuthentications: "publickey",
                        proxyJump: previous, batchMode: false))
            }
        }
        let jump = jumpHosts.isEmpty ? nil : "jh-\(jumpHosts.count - 1)"
        switch target {
        case .password:
            blocks.append(
                SSHHostBlock(
                    alias: "target", hostName: endpoint.host, port: endpoint.port,
                    user: endpoint.username, identityAgent: nil, identitiesOnly: true,
                    preferredAuthentications: "password", proxyJump: jump, batchMode: false))
        case .keySocket(let socket):
            blocks.append(
                SSHHostBlock(
                    alias: "target", hostName: endpoint.host, port: endpoint.port,
                    user: endpoint.username, identityAgent: socket, identitiesOnly: false,
                    preferredAuthentications: "publickey", proxyJump: jump, batchMode: false))
        case .noAuth:
            blocks.append(
                SSHHostBlock(
                    alias: "target", hostName: endpoint.host, port: endpoint.port,
                    user: endpoint.username, identityAgent: nil, identitiesOnly: true,
                    preferredAuthentications: "publickey", proxyJump: jump, batchMode: false))
        }
        return blocks
    }

    private func loadKey(
        agent: AgentManager, pem: String, stored: String?, description: String,
        environment: [String: String]
    ) async throws {
        lock.withLock {
            passphraseContext = stored
            handlerPassphraseConsulted = false
        }
        do {
            try await agent.addKey(pem: Data(pem.utf8), environment: environment)
        } catch {
            guard !lock.withLock({ handlerPassphraseConsulted }) else {
                throw SSHError.authenticationFailed(endpoint: endpoint)
            }
            let response = askHandler(.passphrase(keyDescription: description))
            guard case .value(let secret) = response else {
                throw SSHError.authenticationFailed(endpoint: endpoint)
            }
            lock.withLock { passphraseContext = secret }
            do {
                try await agent.addKey(pem: Data(pem.utf8), environment: environment)
            } catch {
                throw SSHError.authenticationFailed(endpoint: endpoint)
            }
        }
        lock.withLock { passphraseContext = nil }
    }

    private func systemAgentSocket() -> String? {
        if let socket = configuration.systemAgentSocket, !socket.isEmpty {
            return socket
        }
        let inherited = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? ""
        return inherited.isEmpty ? nil : inherited
    }

    private func runMaster(connection: OpenSSHConnection, blocks: [SSHHostBlock]) async throws {
        let paths = connection.paths
        let configText = SSHConfigBuilder.config(
            hosts: blocks, knownHosts: paths.knownHosts,
            globalKnownHosts: paths.globalKnownHosts)
        try configText.write(
            toFile: paths.configFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: paths.configFile)
        try Task.checkCancellation()
        let proc = try SpawnedProcess(
            path: configuration.sshPath,
            arguments: SSHCommandBuilder.masterArguments(
                sshPath: configuration.sshPath, configFile: paths.configFile,
                controlSocket: paths.controlSocket, alias: "target"),
            environment: connection.askpassEnvironment,
            pipeStdout: false,
            pipeStderr: true,
            pipeStdin: false)
        connection.master = proc
        do {
            try await waitForMaster(proc: proc, connection: connection)
        } catch {
            if connection.master === proc {
                connection.master = nil
            }
            throw error
        }
    }

    private func waitForMaster(proc: SpawnedProcess, connection: OpenSSHConnection) async throws {
        let paths = connection.paths
        let check = SSHCommandBuilder.checkArguments(
            sshPath: configuration.sshPath, configFile: paths.configFile,
            controlSocket: paths.controlSocket, alias: "target")
        let slaveEnv = connection.baseEnvironment
        let deadline = Date().addingTimeInterval(configuration.masterTimeout)
        while Date() < deadline {
            if Task.isCancelled {
                proc.kill()
                _ = proc.wait()
                throw SSHError.cancelled
            }
            if !proc.isRunning {
                throw masterFailure(stderr: proc.stderrText)
            }
            if let ready = try? await ProcessRunner.run(
                path: configuration.sshPath, arguments: check, environment: slaveEnv,
                timeout: 10),
                ready.exitCode == 0
            {
                lock.withLock { pendingHostKey = nil }
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        proc.kill()
        _ = proc.wait()
        throw SSHError.timedOut(endpoint: endpoint)
    }

    private func masterFailure(stderr: String) -> SSHError {
        if Task.isCancelled {
            return .cancelled
        }
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pending = lock.withLock({ pendingHostKey }),
            trimmed.contains("Host key verification failed")
                || trimmed.contains("host key is known for")
        {
            return pending.changed
                ? .hostKeyChanged(endpoint: pending.endpoint)
                : .hostKeyRejected(endpoint: pending.endpoint)
        }
        return SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
            ?? .unknown(text: trimmed)
    }

    private func ensureKnownHostsEntry(connection: OpenSSHConnection) async throws {
        guard jumpHosts.isEmpty else { return }
        guard let accepted = lock.withLock({ acceptedHostKey }) else { return }
        let entries = try await KnownHostsStore.findEntries(
            host: endpoint.host, port: endpoint.port, file: connection.paths.knownHosts,
            keygenPath: configuration.keygenPath, environment: connection.baseEnvironment)
        for entry in entries {
            if let parsed = try await KnownHostsStore.fingerprint(
                entryLine: entry, keygenPath: configuration.keygenPath,
                environment: connection.baseEnvironment),
                parsed.keyType == accepted.keyType && parsed.fingerprint == accepted.fingerprint
            {
                return
            }
        }
        try await KnownHostsStore.removeEntries(
            host: endpoint.host, port: endpoint.port, file: connection.paths.knownHosts,
            keygenPath: configuration.keygenPath, environment: connection.baseEnvironment)
        let scan = try? await ProcessRunner.run(
            path: configuration.keyscanPath,
            arguments: [
                "-p", String(endpoint.port), "-t", "rsa,ecdsa,ed25519", endpoint.host,
            ],
            environment: connection.baseEnvironment,
            timeout: 15)
        for line in (scan.map { String(data: $0.stdout, encoding: .utf8) ?? "" } ?? "")
            .components(separatedBy: "\n")
        {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            try? KnownHostsStore.appendEntry(line: trimmed, file: connection.paths.knownHosts)
        }
    }

    private func decide(text: String) -> String? {
        switch SSHPromptClassifier.classify(text) {
        case .hostKeyConfirm(let keyType, let fingerprint, let changed):
            let hop = resolveHostKeyEndpoint(text: text) ?? endpoint
            let old = lock.withLock {
                knownFingerprints[fingerprintKey(host: hop.host, port: hop.port)]?.fingerprint
            }
            lock.withLock { pendingHostKey = (hop, changed) }
            let prompt: SSHPrompt =
                changed
                ? .hostKeyChanged(
                    endpoint: hop, keyType: keyType, oldFingerprint: old,
                    newFingerprint: fingerprint)
                : .hostKeyUnknown(endpoint: hop, keyType: keyType, fingerprint: fingerprint)
            switch askHandler(prompt) {
            case .value:
                lock.withLock { acceptedHostKey = (keyType, fingerprint) }
                return "yes"
            case .decline:
                return "no"
            }
        case .passphrase(let description):
            if let context = lock.withLock({ passphraseContext }) {
                return context
            }
            lock.withLock { handlerPassphraseConsulted = true }
            switch askHandler(.passphrase(keyDescription: description)) {
            case .value(let secret):
                return secret
            case .decline:
                return ""
            }
        case .password(let user, let host):
            let key = passwordKey(user: user, host: host)
            lock.withLock { passwordPromptSeen = true }
            let stored = lock.withLock { storedPasswords[key] }
            let forceHandler = lock.withLock { forceHandlerPassword }
            let used = lock.withLock { usedStoredPasswords.contains(key) }
            if !forceHandler, let stored, !used {
                _ = lock.withLock { usedStoredPasswords.insert(key) }
                return stored
            }
            lock.withLock { handlerPasswordConsulted = true }
            switch askHandler(.password(endpoint: resolvePasswordEndpoint(user: user, host: host))) {
            case .value(let secret):
                return secret
            case .decline:
                return ""
            }
        case .keyboardInteractive:
            let (user, host) = parseChallengeIdentity(text: text)
            let hop =
                user.flatMap { u in host.map { h in resolvePasswordEndpoint(user: u, host: h) } }
                ?? endpoint
            switch askHandler(.keyboardInteractive(endpoint: hop, text: text, echo: false)) {
            case .value(let secret):
                return secret
            case .decline:
                return ""
            }
        case .unknown:
            switch askHandler(.unknown(text: text)) {
            case .value(let secret):
                return secret
            case .decline:
                return ""
            }
        }
    }

    private func askHandler(_ prompt: SSHPrompt) -> SSHPromptResponse {
        let handler = promptHandler
        let box = ResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            let response = await handler(prompt)
            box.set(response)
            semaphore.signal()
        }
        semaphore.wait()
        return box.get() ?? .decline
    }

    private func resolveHostKeyEndpoint(text: String) -> SSHEndpoint? {
        guard let token = firstQuotedToken(text: text) else { return nil }
        let first = token.components(separatedBy: .whitespaces).first ?? token
        let (host, port) = parseHostToken(first)
        return matchEndpoint(host: host, port: port)
    }

    private func firstQuotedToken(text: String) -> String? {
        guard let open = text.firstIndex(of: "'") else { return nil }
        let rest = text[text.index(after: open)...]
        guard let close = rest.firstIndex(of: "'") else { return nil }
        return String(rest[..<close])
    }

    private func parseHostToken(_ token: String) -> (host: String, port: Int?) {
        var bare = token
        if bare.hasPrefix("["), let end = bare.firstIndex(of: "]") {
            let host = String(bare[bare.index(after: bare.startIndex)..<end])
            let port = Int(bare[bare.index(after: end)...].dropFirst())
            return (host, port)
        }
        if let colon = bare.lastIndex(of: ":"), bare[..<colon].allSatisfy({ $0 != ":" }) {
            let port = Int(bare[bare.index(after: colon)...])
            bare = String(bare[..<colon])
            return (bare, port)
        }
        return (bare, nil)
    }

    private func matchEndpoint(host: String, port: Int?) -> SSHEndpoint? {
        for hop in jumpHosts.map(\.endpoint) + [endpoint] {
            guard hop.host == host else { continue }
            if let port, hop.port != port { continue }
            return hop
        }
        return nil
    }

    private func resolvePasswordEndpoint(user: String, host: String) -> SSHEndpoint {
        for hop in jumpHosts.map(\.endpoint) + [endpoint] {
            if hop.username == user, hop.host == host {
                return hop
            }
        }
        return endpoint
    }

    private func parseChallengeIdentity(text: String) -> (user: String?, host: String?) {
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("("), let close = trimmed.firstIndex(of: ")") {
                let inside = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
                let parts = inside.components(separatedBy: "@")
                if parts.count == 2 {
                    return (parts[0], parts[1])
                }
            }
        }
        return (nil, nil)
    }
}
