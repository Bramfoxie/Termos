import Foundation
import TermosCore

private let sshLog = AppLog(category: .ssh)

public struct OpenSSHConfiguration: Sendable {
    public var sshDirectory: String
    public var stateDirectory: String
    public var askpassPath: String
    public var systemAgentSocket: String?
    public var masterTimeout: TimeInterval
    /// Fraction of a second a UI prompt may take before it counts as declined.
    /// Bounds handler stalls so cancellation and cleanup always proceed.
    public var promptTimeout: TimeInterval
    /// Caps buffered exec output in bytes. Exceeding it fails the exec
    /// instead of growing memory without bound. Nil disables the cap.
    public var execOutputLimit: Int?
    /// Default deadline for exec when the caller passes no timeout.
    public var execTimeout: TimeInterval

    public init(
        sshDirectory: String = "/usr/bin",
        stateDirectory: String,
        askpassPath: String,
        systemAgentSocket: String? = nil,
        masterTimeout: TimeInterval = 30,
        promptTimeout: TimeInterval = 300,
        execOutputLimit: Int? = 64 * 1024 * 1024,
        execTimeout: TimeInterval = 60
    ) {
        self.sshDirectory = sshDirectory
        self.stateDirectory = stateDirectory
        self.askpassPath = askpassPath
        self.systemAgentSocket = systemAgentSocket
        self.masterTimeout = masterTimeout
        self.promptTimeout = promptTimeout
        self.execOutputLimit = execOutputLimit
        self.execTimeout = execTimeout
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

private final class PromptAnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var response: SSHPromptResponse?
    private var decided = false

    @discardableResult
    func set(_ response: SSHPromptResponse) -> Bool {
        lock.withLock {
            guard !decided else { return false }
            decided = true
            self.response = response
            return true
        }
    }

    func take() -> SSHPromptResponse? {
        lock.withLock { response }
    }
}

private enum TargetAuth {
    case password
    case keySocket(String)
    case noAuth
}

private struct PasswordAttemptState: Sendable {
    var stored: String?
    var usedStored = false
    var promptSeen = false
    var handlerConsulted = false
    var forceHandler = false
}

private final class ConnectionAttempt: @unchecked Sendable {
    private let configuration: OpenSSHConfiguration
    private let endpoint: SSHEndpoint
    private let credentials: [SSHCredential]
    private let jumpHosts: [SSHJumpHost]
    private let promptHandler: SSHPromptHandler
    private let lock = NSLock()

    private var passwordStates: [String: PasswordAttemptState] = [:]
    private var passphraseContext: String?
    private var handlerPassphraseConsulted = false
    private var pendingHostKey: (
        endpoint: SSHEndpoint, changed: Bool, keyType: String, fingerprint: String, declined: Bool
    )?
    private var acceptedHostKeys: [String: (keyType: String, fingerprint: String)] = [:]
    private var knownFingerprints: [String: (keyType: String, fingerprint: String)] = [:]
    private var hopAgents: [Int: AgentManager] = [:]
    private var hopLoadFailed: Set<Int> = []
    private var lastAuthFailureWasLocal = false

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
        for hop in jumpHosts {
            try validateEndpoint(hop.endpoint)
        }
        try validateEndpoint(endpoint)
        SSHSignalHandling.ignoreSIGPIPE()
        await SSHStaleSweep.sweep(
            stateDirectory: configuration.stateDirectory, configuration: configuration)
        let connection = OpenSSHConnection(configuration: configuration, endpoint: endpoint)
        // Runtime paths carry only 24 random bits; never share a live
        // connection's directory, sockets or pid files.
        var collisions = 0
        while OpenSSHConnection.liveDirectories().contains(connection.paths.directory),
            collisions < 16
        {
            connection.regeneratePaths()
            collisions += 1
        }
        guard !OpenSSHConnection.liveDirectories().contains(connection.paths.directory) else {
            throw SSHError.unknown(text: "could not reserve a runtime directory")
        }
        do {
            try await prepare(connection: connection)
            connection.emit(.connecting)
            for (index, credential) in credentials.enumerated() {
                try Task.checkCancellation()
                if index == 0 {
                    connection.emit(.authenticating)
                }
                do {
                    try await runCredential(credential, index: index, connection: connection)
                    try await verifyPinnedEntries(connection: connection)
                    connection.emit(.connected)
                    connection.finishConnect()
                    return connection
                } catch let error as SSHError {
                    if case .authenticationFailed = error,
                        !lock.withLock({ lastAuthFailureWasLocal })
                    {
                        continue
                    }
                    connection.emit(.disconnected(.lost(error)))
                    connection.discard()
                    throw error
                }
            }
            let terminal = SSHError.authenticationFailed(endpoint: endpoint)
            connection.emit(.disconnected(.lost(terminal)))
            connection.discard()
            throw terminal
        } catch {
            connection.discard()
            if error is CancellationError {
                connection.emit(.disconnected(.cancelled))
                throw SSHError.cancelled
            }
            throw error
        }
    }

    private func prepare(connection: OpenSSHConnection) async throws {
        let paths = connection.paths
        guard paths.controlSocket.utf8.count <= SSHConnectionPaths.maxControlSocketLength else {
            throw SSHError.unknown(text: "control socket path exceeds 86 bytes: \(paths.controlSocket)")
        }
        guard paths.askpassSocket.utf8.count < 104, paths.agentSocket(tag: "t0").utf8.count < 104
        else {
            throw SSHError.unknown(text: "socket path exceeds 104 bytes under \(paths.socketDirectory)")
        }
        do {
            try SSHRuntimeValidation.prepareSocketDirectory(configuration.stateDirectory)
            try SSHRuntimeValidation.prepareSocketDirectory(paths.directory)
            if !FileManager.default.fileExists(atPath: paths.knownHosts) {
                try Data().write(to: URL(fileURLWithPath: paths.knownHosts), options: [.atomic])
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: paths.knownHosts)
            }
            if !FileManager.default.fileExists(atPath: paths.globalKnownHosts) {
                try Data().write(
                    to: URL(fileURLWithPath: paths.globalKnownHosts), options: [.atomic])
            }
            try SSHRuntimeValidation.prepareSocketDirectory(paths.socketDirectory)
        } catch {
            SSHDebugLog.log("prepare-files failed: \(error)", tag: tag())
            throw error
        }
        let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }
            .joined()
        let server = AskPassServer(
            socketPath: paths.askpassSocket, tag: tag(), token: token,
            answerTimeout: .seconds(Int(configuration.promptTimeout) + 30)
        ) { [weak self] _, text in
            await self?.decide(text: text)
        }
        try server.start()
        connection.server = server
        let slaveConfig = SSHConfigBuilder.config(
            hosts: buildSlaveBlocks(), knownHosts: paths.knownHosts,
            globalKnownHosts: paths.globalKnownHosts)
        do {
            try slaveConfig.write(
                toFile: paths.slaveConfigFile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: paths.slaveConfigFile)
        } catch {
            SSHDebugLog.log("slave-config-write failed: \(error)", tag: tag())
            throw error
        }
        let base = SSHCommandBuilder.baseEnvironment(
            home: configuration.stateDirectory, sshDirectory: configuration.sshDirectory)
        connection.baseEnvironment = base
        connection.askpassEnvironment = SSHCommandBuilder.askpassEnvironment(
            base: base, askpassPath: configuration.askpassPath, socketPath: paths.askpassSocket)
        connection.askpassEnvironment["TERMOS_ASKPASS_TOKEN"] = token
        OpenSSHConnection.markLive(paths.directory)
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

    private func tag() -> String {
        ((configuration.stateDirectory as NSString).lastPathComponent)
    }

    private func validateEndpoint(_ endpoint: SSHEndpoint) throws {
        do {
            try SSHInputValidation.validate(endpoint)
        } catch let error as SSHValidationError {
            switch error {
            case .invalidHost(let host):
                throw SSHError.unknown(text: "invalid SSH host: \(host)")
            case .invalidUser(let user):
                throw SSHError.unknown(text: "invalid SSH username: \(user)")
            case .invalidPort(let port):
                throw SSHError.unknown(text: "invalid SSH port: \(port)")
            }
        }
    }

    private func knownHostsFile() -> String {
        (configuration.stateDirectory as NSString).appendingPathComponent("kh")
    }

    private func fingerprintKey(host: String, port: Int) -> String {
        "\(host):\(port)"
    }

    private func passwordStateKey(endpoint: SSHEndpoint) -> String {
        "\(endpoint.username)@\(endpoint.host):\(endpoint.port)"
    }

    private func allEndpoints() -> [SSHEndpoint] {
        jumpHosts.map(\.endpoint) + [endpoint]
    }

    private func uniquePasswordEndpoint(user: String, host: String) -> SSHEndpoint? {
        let matches = allEndpoints().filter { $0.username == user && $0.host == host }
        return matches.count == 1 ? matches[0] : nil
    }

    private func needsHandlerPassword() -> Bool {
        lock.withLock {
            passwordStates.values.contains { $0.promptSeen && !$0.handlerConsulted }
        }
    }

    private func forceHandlerPasswords() {
        lock.withLock {
            for key in passwordStates.keys {
                if passwordStates[key]?.promptSeen == true,
                    passwordStates[key]?.handlerConsulted == false
                {
                    passwordStates[key]?.forceHandler = true
                }
            }
        }
    }

    private func runCredential(
        _ credential: SSHCredential, index: Int, connection: OpenSSHConnection
    ) async throws {
        try Task.checkCancellation()
        lock.withLock {
            passwordStates = [:]
            passphraseContext = nil
            handlerPassphraseConsulted = false
            pendingHostKey = nil
            lastAuthFailureWasLocal = false
        }
        try await prepareHops(connection: connection)
        switch credential {
        case .password(let password):
            lock.withLock {
                passwordStates[passwordStateKey(endpoint: endpoint)] = PasswordAttemptState(
                    stored: password)
            }
            let blocks = try await buildBlocks(connection: connection, target: .password)
            do {
                try await runMaster(connection: connection, blocks: blocks)
            } catch let error as SSHError {
                guard case .authenticationFailed = error,
                    !lock.withLock({ lastAuthFailureWasLocal }),
                    needsHandlerPassword()
                else {
                    throw error
                }
                forceHandlerPasswords()
                try await runMaster(connection: connection, blocks: blocks)
            }
        case .privateKey(let pem, let passphrase):
            let manager = AgentManager(
                socketPath: connection.paths.agentSocket(tag: "t\(index)"),
                agentPath: configuration.agentPath,
                addPath: configuration.addPath)
            connection.addAgent(manager)
            try await manager.start(environment: connection.baseEnvironment)
            try await loadKey(
                agent: manager, pem: pem, stored: passphrase, description: "private key",
                environment: connection.askpassEnvironment, endpoint: endpoint)
            let blocks = try await buildBlocks(
                connection: connection,
                target: .keySocket(connection.paths.agentSocket(tag: "t\(index)")))
            try await runMaster(connection: connection, blocks: blocks)
        case .agent:
            guard let socket = systemAgentSocket() else {
                throw SSHError.authenticationFailed(endpoint: endpoint)
            }
            let blocks = try await buildBlocks(
                connection: connection, target: .keySocket(socket))
            try await runMaster(connection: connection, blocks: blocks)
        case .none:
            let blocks = try await buildBlocks(
                connection: connection, target: .noAuth)
            try await runMaster(connection: connection, blocks: blocks)
        }
    }

    private func prepareHops(connection: OpenSSHConnection) async throws {
        for (index, hop) in jumpHosts.enumerated() {
            if lock.withLock({ hopAgents[index] }) != nil
                || lock.withLock({ hopLoadFailed.contains(index) })
            {
                continue
            }
            let keys = hop.credentials.compactMap { credential -> (pem: String, passphrase: String?)? in
                if case .privateKey(let pem, let passphrase) = credential {
                    return (pem, passphrase)
                }
                return nil
            }
            guard !keys.isEmpty else { continue }
            let manager = AgentManager(
                socketPath: connection.paths.agentSocket(tag: "h\(index)"),
                agentPath: configuration.agentPath,
                addPath: configuration.addPath)
            connection.addAgent(manager)
            do {
                try await manager.start(environment: connection.baseEnvironment)
                for key in keys {
                    try await loadKey(
                        agent: manager, pem: key.pem, stored: key.passphrase,
                        description:
                            "private key (\(hop.endpoint.username)@\(hop.endpoint.host))",
                        environment: connection.askpassEnvironment, endpoint: hop.endpoint)
                }
                lock.withLock {
                    hopAgents[index] = manager
                }
            } catch {
                lock.withLock { hopLoadFailed.insert(index) }
                throw SSHError.authenticationFailed(endpoint: hop.endpoint)
            }
        }
    }

    private func buildBlocks(
        connection: OpenSSHConnection, target: TargetAuth
    ) async throws -> [SSHHostBlock] {
        var blocks: [SSHHostBlock] = []
        for (index, hop) in jumpHosts.enumerated() {
            let previous = index == 0 ? nil : "jh-\(index - 1)"
            let credentials = hop.credentials.isEmpty ? [.none] : hop.credentials
            var methods: [String] = []
            var identityAgent: String?
            var identitiesOnly = true
            for credential in credentials {
                switch credential {
                case .none:
                    break
                case .agent:
                    guard let socket = systemAgentSocket() else {
                        throw SSHError.authenticationFailed(endpoint: hop.endpoint)
                    }
                    if identityAgent == nil, lock.withLock({ hopAgents[index] }) == nil {
                        identityAgent = socket
                        identitiesOnly = false
                    }
                    if !methods.contains("publickey") { methods.append("publickey") }
                case .password(let password):
                    lock.withLock {
                        passwordStates[passwordStateKey(endpoint: hop.endpoint)] =
                            PasswordAttemptState(stored: password)
                    }
                    if !methods.contains("password") { methods.append("password") }
                case .privateKey:
                    guard let agent = lock.withLock({ hopAgents[index] }), agent.isRunning else {
                        throw SSHError.authenticationFailed(endpoint: hop.endpoint)
                    }
                    identityAgent = agent.socketPath
                    identitiesOnly = false
                    if !methods.contains("publickey") { methods.append("publickey") }
                }
            }
            blocks.append(
                SSHHostBlock(
                    alias: "jh-\(index)", hostName: hop.endpoint.host, port: hop.endpoint.port,
                    user: hop.endpoint.username, identityAgent: identityAgent,
                    identitiesOnly: identitiesOnly,
                    preferredAuthentications: methods.isEmpty ? "publickey" : methods.joined(separator: ","),
                    proxyJump: previous))
        }
        let jump = jumpHosts.isEmpty ? nil : "jh-\(jumpHosts.count - 1)"
        switch target {
        case .password:
            blocks.append(
                SSHHostBlock(
                    alias: "target", hostName: endpoint.host, port: endpoint.port,
                    user: endpoint.username, identityAgent: nil, identitiesOnly: true,
                    preferredAuthentications: "password", proxyJump: jump))
        case .keySocket(let socket):
            blocks.append(
                SSHHostBlock(
                    alias: "target", hostName: endpoint.host, port: endpoint.port,
                    user: endpoint.username, identityAgent: socket, identitiesOnly: false,
                    preferredAuthentications: "publickey", proxyJump: jump))
        case .noAuth:
            blocks.append(
                SSHHostBlock(
                    alias: "target", hostName: endpoint.host, port: endpoint.port,
                    user: endpoint.username, identityAgent: nil, identitiesOnly: true,
                    preferredAuthentications: "publickey", proxyJump: jump))
        }
        return blocks
    }

    private func buildSlaveBlocks() -> [SSHHostBlock] {
        var blocks: [SSHHostBlock] = []
        for (index, hop) in jumpHosts.enumerated() {
            blocks.append(
                SSHHostBlock(
                    alias: "jh-\(index)", hostName: hop.endpoint.host, port: hop.endpoint.port,
                    user: hop.endpoint.username, identityAgent: nil, identitiesOnly: true,
                    preferredAuthentications: nil, proxyJump: nil,
                    strictHostKeys: true, slave: true))
        }
        blocks.append(
            SSHHostBlock(
                alias: "target", hostName: endpoint.host, port: endpoint.port,
                user: endpoint.username, identityAgent: nil, identitiesOnly: true,
                preferredAuthentications: nil, proxyJump: nil,
                strictHostKeys: true, slave: true))
        return blocks
    }

    private func loadKey(
        agent: AgentManager, pem: String, stored: String?, description: String,
        environment: [String: String], endpoint: SSHEndpoint
    ) async throws {
        lock.withLock {
            passphraseContext = stored
            handlerPassphraseConsulted = false
        }
        defer { lock.withLock { passphraseContext = nil } }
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
    }

    private func systemAgentSocket() -> String? {
        if let socket = configuration.systemAgentSocket, !socket.isEmpty {
            return socket
        }
        let inherited = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? ""
        return inherited.isEmpty ? nil : inherited
    }

    private func renderMasterConfig(blocks: [SSHHostBlock], connection: OpenSSHConnection) throws {
        let paths = connection.paths
        let configText = SSHConfigBuilder.config(
            hosts: blocks, knownHosts: paths.knownHosts,
            globalKnownHosts: paths.globalKnownHosts)
        SSHDebugLog.log(
            "master-config kh-exists=\(FileManager.default.fileExists(atPath: paths.knownHosts)) kh-bytes=\((try? Data(contentsOf: URL(fileURLWithPath: paths.knownHosts)))?.count ?? -1)",
            tag: tag())
        do {
            try configText.write(
                toFile: paths.configFile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: paths.configFile)
        } catch {
            SSHDebugLog.log("config-write failed: \(error)", tag: tag())
            throw error
        }
    }

    private func strictBlocks(_ blocks: [SSHHostBlock]) -> [SSHHostBlock] {
        blocks.map { block in
            var copy = block
            copy.strictHostKeys = true
            return copy
        }
    }

    private func runMaster(connection: OpenSSHConnection, blocks: [SSHHostBlock]) async throws {
        let paths = connection.paths
        try renderMasterConfig(blocks: blocks, connection: connection)
        try Task.checkCancellation()
        var changedRetries = 0
        while true {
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
            SSHDebugLog.log("master-spawned pid=\(proc.pid)", tag: tag())
            try? String(proc.pid).write(
                toFile: (paths.directory as NSString).appendingPathComponent("master.pid"),
                atomically: true, encoding: .utf8)
            do {
                if try await waitForMaster(proc: proc, connection: connection) {
                    if changedRetries >= jumpHosts.count + 1 {
                        throw SSHError.hostKeyChanged(endpoint: endpoint)
                    }
                    changedRetries += 1
                    try renderMasterConfig(
                        blocks: strictBlocks(blocks), connection: connection)
                    continue
                }
                return
            } catch {
                if connection.master === proc {
                    connection.master = nil
                }
                throw error
            }
        }
    }

    private func waitForMaster(proc: SpawnedProcess, connection: OpenSSHConnection) async throws
        -> Bool
    {
        let paths = connection.paths
        let check = SSHCommandBuilder.checkArguments(
            sshPath: configuration.sshPath, configFile: paths.slaveConfigFile,
            controlSocket: paths.controlSocket, alias: "target")
        let slaveEnv = connection.baseEnvironment
        let deadline = Date().addingTimeInterval(configuration.masterTimeout)
        while Date() < deadline {
            if Task.isCancelled {
                SSHDebugLog.log("master-cancel kill pid=\(proc.pid)", tag: tag())
                proc.kill()
                _ = proc.waitForExit(timeout: 2)
                throw SSHError.cancelled
            }
            if !proc.isRunning {
                return try await handleMasterExit(stderr: proc.stderrText, connection: connection)
            }
            if let ready = try? await ProcessRunner.run(
                path: configuration.sshPath, arguments: check, environment: slaveEnv,
                timeout: 10),
                ready.exitCode == 0
            {
                // `ssh -O check` reports on either stream depending on version.
                let text =
                    (String(data: ready.stdout, encoding: .utf8) ?? "")
                    + "\n" + (String(data: ready.stderr, encoding: .utf8) ?? "")
                guard SSHCommandBuilder.checkOutputMatchesPid(text, pid: proc.pid) else {
                    continue
                }
                lock.withLock { pendingHostKey = nil }
                return false
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        proc.kill()
        SSHDebugLog.log("master-timeout kill pid=\(proc.pid)", tag: tag())
        _ = proc.waitForExit(timeout: 2)
        throw SSHError.timedOut(endpoint: endpoint)
    }

    private func handleMasterExit(stderr: String, connection: OpenSSHConnection) async throws
        -> Bool
    {
        if Task.isCancelled {
            throw SSHError.cancelled
        }
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        sshLog.logger.info(
            "master exited: \(trimmed.prefix(500), privacy: .public)")
        SSHDebugLog.log("master-exit: \(trimmed.prefix(500))", tag: tag())
        if let pending = lock.withLock({ pendingHostKey }),
            trimmed.contains("Host key verification failed")
                || trimmed.contains("host key is known for")
        {
            if pending.declined || !pending.changed {
                throw pending.changed
                    ? SSHError.hostKeyChanged(endpoint: pending.endpoint)
                    : SSHError.hostKeyRejected(endpoint: pending.endpoint)
            }
            let alreadyAccepted = lock.withLock {
                acceptedHostKeys[fingerprintKey(host: pending.endpoint.host, port: pending.endpoint.port)] != nil
            }
            if alreadyAccepted {
                throw SSHError.hostKeyChanged(endpoint: pending.endpoint)
            }
            return try await changedFlow(
                endpoint: pending.endpoint, keyType: pending.keyType,
                oldFingerprint: lock.withLock({
                    knownFingerprints[fingerprintKey(host: pending.endpoint.host, port: pending.endpoint.port)]?
                        .fingerprint
                }),
                newFingerprint: pending.fingerprint.isEmpty ? nil : pending.fingerprint,
                scannedLines: [],
                connection: connection)
        }
        if trimmed.contains("REMOTE HOST IDENTIFICATION HAS CHANGED")
            || trimmed.contains("has changed and you have requested strict checking")
        {
            let changedEndpoint = parseChangedEndpoint(stderr: trimmed) ?? endpoint
            let keyType = parseOffendingKeyType(stderr: trimmed) ?? ""
            return try await changedFlow(
                endpoint: changedEndpoint, keyType: keyType, oldFingerprint: nil,
                newFingerprint: nil, scannedLines: nil, connection: connection)
        }
        let failure = SSHFailureClassifier.classify(
            exitCode: 255, stderr: stderr, endpoint: endpoint)
            ?? .unknown(text: trimmed)
        if case .authenticationFailed = failure {
            lock.withLock {
                lastAuthFailureWasLocal = SSHFailureClassifier.isLocalFailure(stderr: trimmed)
            }
            if lock.withLock({ lastAuthFailureWasLocal }) {
                throw failure
            }
        }
        if !lock.withLock({ acceptedHostKeys.isEmpty }),
            trimmed.contains("Host key verification failed")
        {
            throw SSHError.hostKeyChanged(endpoint: endpoint)
        }
        throw failure
    }

    private func changedFlow(
        endpoint changedEndpoint: SSHEndpoint,
        keyType: String,
        oldFingerprint: String?,
        newFingerprint: String?,
        scannedLines: [String]?,
        connection: OpenSSHConnection
    ) async throws -> Bool {
        var resolvedKeyType = keyType
        var resolvedNew = newFingerprint
        var approvedLine: String?
        if resolvedNew == nil {
            var lines = scannedLines ?? []
            if lines.isEmpty {
                lines = (try? await scanHostKeys(
                    endpoint: changedEndpoint, environment: connection.baseEnvironment)) ?? []
            }
            if let line = pickKeyLine(lines, keyType: keyType),
                let parsed = try? await KnownHostsStore.fingerprint(
                    entryLine: line, keygenPath: configuration.keygenPath,
                    environment: connection.baseEnvironment)
            {
                resolvedKeyType = parsed.keyType
                resolvedNew = parsed.fingerprint
                approvedLine = line
            }
        }
        guard let newFingerprint = resolvedNew else {
            throw SSHError.hostKeyChanged(endpoint: changedEndpoint)
        }
        var old = oldFingerprint
        if old == nil {
            old = try? await storedFingerprint(
                endpoint: changedEndpoint, keyType: keyType,
                environment: connection.baseEnvironment)
        }
        switch await askHandler(
            .hostKeyChanged(
                endpoint: changedEndpoint, keyType: resolvedKeyType, oldFingerprint: old,
                newFingerprint: newFingerprint))
        {
        case .accept:
            if let approvedLine {
                try await KnownHostsStore.commit(
                    host: changedEndpoint.host, port: changedEndpoint.port,
                    lines: [approvedLine], file: connection.paths.knownHosts,
                    keygenPath: configuration.keygenPath,
                    environment: connection.baseEnvironment)
            }
            lock.withLock {
                acceptedHostKeys[
                    fingerprintKey(host: changedEndpoint.host, port: changedEndpoint.port)] = (
                    resolvedKeyType, newFingerprint)
            }
            return true
        case .value, .decline:
            throw SSHError.hostKeyChanged(endpoint: changedEndpoint)
        }
    }

    private func scanHostKeys(endpoint: SSHEndpoint, environment: [String: String]) async throws
        -> [String]
    {
        let scan = try await ProcessRunner.run(
            path: configuration.keyscanPath,
            arguments: [
                configuration.keyscanPath, "-p", String(endpoint.port), "-t",
                "rsa,ecdsa,ed25519", "--", endpoint.host,
            ],
            environment: environment,
            timeout: 15)
        guard scan.exitCode == 0 else { return [] }
        return (String(data: scan.stdout, encoding: .utf8) ?? "")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    private func pickKeyLine(_ lines: [String], keyType: String) -> String? {
        let want = keyType.lowercased()
        return lines.first { $0.lowercased().contains(want) } ?? lines.first
    }

    private func storedFingerprint(
        endpoint: SSHEndpoint, keyType: String, environment: [String: String]
    ) async throws -> String? {
        let entries = try await KnownHostsStore.findEntries(
            host: endpoint.host, port: endpoint.port, file: knownHostsFile(),
            keygenPath: configuration.keygenPath, environment: environment)
        for entry in entries {
            if let parsed = try await KnownHostsStore.fingerprint(
                entryLine: entry, keygenPath: configuration.keygenPath, environment: environment),
                parsed.keyType.lowercased() == keyType.lowercased()
            {
                return parsed.fingerprint
            }
        }
        return nil
    }

    private func parseChangedEndpoint(stderr: String) -> SSHEndpoint? {
        guard
            let match = Self.changedEndpointPattern.firstMatch(
                in: stderr, range: NSRange(stderr.startIndex..., in: stderr)),
            match.range(at: 1).location != NSNotFound,
            let range = Range(match.range(at: 1), in: stderr)
        else {
            return nil
        }
        let (host, port) = parseHostToken(String(stderr[range]))
        return matchEndpoint(host: host, port: port)
    }

    private func parseOffendingKeyType(stderr: String) -> String? {
        guard
            let match = Self.offendingKeyPattern.firstMatch(
                in: stderr, range: NSRange(stderr.startIndex..., in: stderr)),
            match.range(at: 1).location != NSNotFound,
            let range = Range(match.range(at: 1), in: stderr)
        else {
            return nil
        }
        return String(stderr[range])
    }

    private static let changedEndpointPattern = try! NSRegularExpression(
        pattern: "Host key for (\\S+) has changed")
    private static let offendingKeyPattern = try! NSRegularExpression(
        pattern: "Offending (\\S+) key in")

    private func verifyPinnedEntries(connection: OpenSSHConnection) async throws {
        let accepted = lock.withLock { acceptedHostKeys }
        guard !accepted.isEmpty else { return }
        for (key, approved) in accepted {
            let parts = key.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let port = Int(parts[1]) else { continue }
            try await verifyPinnedEntry(
                host: String(parts[0]), port: port, approved: approved,
                connection: connection)
        }
    }

    private func verifyPinnedEntry(
        host: String, port: Int, approved: (keyType: String, fingerprint: String),
        connection: OpenSSHConnection
    ) async throws {
        let entries = try await KnownHostsStore.findEntries(
            host: host, port: port, file: connection.paths.knownHosts,
            keygenPath: configuration.keygenPath, environment: connection.baseEnvironment)
        var matching: [String] = []
        for entry in entries {
            if let parsed = try await KnownHostsStore.fingerprint(
                entryLine: entry, keygenPath: configuration.keygenPath,
                environment: connection.baseEnvironment),
                parsed.keyType.lowercased() == approved.keyType.lowercased(),
                parsed.fingerprint == approved.fingerprint
            {
                matching.append(entry)
            }
        }
        if matching.count == entries.count, !matching.isEmpty, entries.count == 1 {
            return
        }
        // Otherwise re-resolve against the live key and commit exactly that
        // line. This also collapses duplicates ssh appended concurrently
        // outside the trust lock, and drops lines that no longer match.
        let scanned = (try? await scanHostKeys(
            endpoint: SSHEndpoint(host: host, port: port, username: ""),
            environment: connection.baseEnvironment)) ?? []
        if let line = pickKeyLine(scanned, keyType: approved.keyType),
            let parsed = try? await KnownHostsStore.fingerprint(
                entryLine: line, keygenPath: configuration.keygenPath,
                environment: connection.baseEnvironment),
            parsed.keyType.lowercased() == approved.keyType.lowercased(),
            parsed.fingerprint == approved.fingerprint
        {
            try await KnownHostsStore.commit(
                host: host, port: port, lines: [line], file: connection.paths.knownHosts,
                keygenPath: configuration.keygenPath, environment: connection.baseEnvironment)
            return
        }
        throw SSHError.hostKeyChanged(
            endpoint: matchEndpoint(host: host, port: port) ?? endpoint)
    }

    private func decide(text: String) async -> String? {
        let classified = SSHPromptClassifier.classify(text)
        sshLog.logger.debug("askpass prompt: \(String(describing: classified), privacy: .public)")
        SSHDebugLog.log("askpass-classified: \(String(describing: classified))", tag: tag())
        SSHDebugLog.log("askpass-text len=\(text.count)", tag: tag())
        switch classified {
        case .hostKeyConfirm(let keyType, let fingerprint, let changed):
            let hop = resolveHostKeyEndpoint(text: text) ?? endpoint
            let old = lock.withLock {
                knownFingerprints[fingerprintKey(host: hop.host, port: hop.port)]?.fingerprint
            }
            lock.withLock {
                pendingHostKey = (hop, changed, keyType, fingerprint, false)
            }
            let prompt: SSHPrompt =
                changed
                ? .hostKeyChanged(
                    endpoint: hop, keyType: keyType, oldFingerprint: old,
                    newFingerprint: fingerprint)
                : .hostKeyUnknown(endpoint: hop, keyType: keyType, fingerprint: fingerprint)
            switch await askHandler(prompt) {
            case .accept:
                lock.withLock {
                    acceptedHostKeys[fingerprintKey(host: hop.host, port: hop.port)] = (
                        keyType, fingerprint)
                }
                return "yes"
            case .value, .decline:
                lock.withLock {
                    if var pending = pendingHostKey {
                        pending.declined = true
                        pendingHostKey = pending
                    }
                }
                return "no"
            }
        case .passphrase(let description):
            if let context = lock.withLock({ passphraseContext }) {
                return context
            }
            lock.withLock { handlerPassphraseConsulted = true }
            switch await askHandler(.passphrase(keyDescription: description)) {
            case .value(let secret):
                return secret
            case .accept, .decline:
                return ""
            }
        case .password(let user, let host):
            if let resolved = uniquePasswordEndpoint(user: user, host: host) {
                let key = passwordStateKey(endpoint: resolved)
                lock.withLock {
                    if var state = passwordStates[key] {
                        state.promptSeen = true
                        passwordStates[key] = state
                    }
                }
                if let state = lock.withLock({ passwordStates[key] }),
                    !state.forceHandler, let stored = state.stored, !state.usedStored
                {
                    lock.withLock {
                        if var current = passwordStates[key] {
                            current.usedStored = true
                            passwordStates[key] = current
                        }
                    }
                    return stored
                }
                lock.withLock {
                    if var current = passwordStates[key] {
                        current.handlerConsulted = true
                        passwordStates[key] = current
                    }
                }
                switch await askHandler(.password(endpoint: resolved)) {
                case .value(let secret):
                    return secret
                case .accept, .decline:
                    return ""
                }
            }
            switch await askHandler(
                .password(endpoint: resolvePasswordEndpoint(user: user, host: host))
            ) {
            case .value(let secret):
                return secret
            case .accept, .decline:
                return ""
            }
        case .keyboardInteractive:
            let (user, host) = parseChallengeIdentity(text: text)
            let hop =
                user.flatMap { u in host.map { h in resolvePasswordEndpoint(user: u, host: h) } }
                ?? endpoint
            switch await askHandler(.keyboardInteractive(endpoint: hop, text: text, echo: false)) {
            case .value(let secret):
                return secret
            case .accept, .decline:
                return ""
            }
        case .unknown:
            switch await askHandler(.unknown(text: text)) {
            case .value(let secret):
                return secret
            case .accept, .decline:
                return ""
            }
        }
    }

    private func askHandler(_ prompt: SSHPrompt) -> SSHPromptResponse {
        if Task.isCancelled {
            return .decline
        }
        let handler = promptHandler
        let box = PromptAnswerBox()
        let semaphore = DispatchSemaphore(value: 0)
        let timeout = configuration.promptTimeout
        Task {
            let response = await handler(prompt)
            if box.set(response) {
                semaphore.signal()
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(timeout))
            if box.set(.decline) {
                semaphore.signal()
            }
        }
        semaphore.wait()
        return box.take() ?? .decline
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
