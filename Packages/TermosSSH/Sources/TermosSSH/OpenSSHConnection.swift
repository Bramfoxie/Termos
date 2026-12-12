import Foundation

public final class OpenSSHConnection: SSHConnection, @unchecked Sendable {
    private static let liveLock = NSLock()
    private nonisolated(unsafe) static var liveDirectorySet: Set<String> = []

    static func liveDirectories() -> Set<String> {
        liveLock.withLock { liveDirectorySet }
    }

    static func markLive(_ directory: String) {
        liveLock.withLock { liveDirectorySet.insert(directory) }
    }

    static func markGone(_ directory: String) {
        liveLock.withLock { liveDirectorySet.remove(directory) }
    }

    let configuration: OpenSSHConfiguration
    let endpoint: SSHEndpoint
    let paths: SSHConnectionPaths
    let lock = NSLock()
    private let stateStream: AsyncStream<SSHConnectionState>
    private let stateContinuation: AsyncStream<SSHConnectionState>.Continuation
    var finished = false
    var alive = true
    private var monitor: Task<Void, Never>?
    private var shells: [OpenSSHShell] = []

    var master: SpawnedProcess?
    var agents: [AgentManager] = []
    var server: AskPassServer?
    var lastExchanges: [AskPassExchange] = []
    var baseEnvironment: [String: String] = [:]
    var askpassEnvironment: [String: String] = [:]
    var closing = false

    public var state: AsyncStream<SSHConnectionState> {
        stateStream
    }

    init(configuration: OpenSSHConfiguration, endpoint: SSHEndpoint) {
        self.configuration = configuration
        self.endpoint = endpoint
        self.paths = SSHConnectionPaths.make(
            stateDirectory: configuration.stateDirectory, endpoint: endpoint)
        let (stream, continuation) = AsyncStream.makeStream(
            of: SSHConnectionState.self, bufferingPolicy: .unbounded)
        self.stateStream = stream
        self.stateContinuation = continuation
    }

    func addAgent(_ agent: AgentManager) {
        lock.withLock { agents.append(agent) }
    }

    func stopPrivateAgents() {
        let running = lock.withLock { agents }
        lock.withLock { agents = [] }
        for agent in running {
            agent.stop()
        }
    }

    func emit(_ value: SSHConnectionState) {
        let continuation = lock.withLock { finished ? nil : stateContinuation }
        continuation?.yield(value)
    }

    func finishConnect() {
        let exchanges = lock.withLock { server?.recordedExchanges ?? [] }
        stopPrivateAgents()
        lock.withLock {
            lastExchanges = exchanges
            server?.stop()
            server = nil
        }
        startMonitor()
    }

    func discard() {
        cleanup()
        lock.withLock {
            if !finished {
                finished = true
                stateContinuation.finish()
            }
        }
    }

    public func exec(_ command: String, stdin: Data?) async throws -> ExecResult {
        guard lock.withLock({ alive && !finished }) else {
            throw SSHError.connectionLost
        }
        let argv = SSHCommandBuilder.execArguments(
            sshPath: configuration.sshPath, configFile: paths.slaveConfigFile,
            controlSocket: paths.controlSocket, alias: "target", command: command)
        let result = try await ProcessRunner.run(
            path: configuration.sshPath,
            arguments: argv,
            environment: baseEnvironment,
            stdin: stdin,
            timeout: nil)
        if result.exitCode == 255, isControlFailure(text: slaveText(result)) {
            noteDeadMaster()
            throw SSHError.connectionLost
        }
        SSHDebugLog.log(
            "exec exit=\(result.exitCode) out=\(result.stdout.count)B err=\(result.stderr.count)B: \(command.prefix(80))",
            tag: (configuration.stateDirectory as NSString).lastPathComponent)
        return ExecResult(
            stdout: result.stdout, stderr: result.stderr, exitStatus: result.exitCode)
    }

    public func close() async {
        lock.withLock { closing = true }
        for shell in lock.withLock({ shells }) {
            await shell.close()
        }
        let proc = lock.withLock { master }
        if let proc, proc.isRunning {
            _ = try? await ProcessRunner.run(
                path: configuration.sshPath,
                arguments: SSHCommandBuilder.stopArguments(
                    sshPath: configuration.sshPath, configFile: paths.slaveConfigFile,
                    controlSocket: paths.controlSocket, alias: "target"),
                environment: baseEnvironment,
                timeout: 5)
        }
        cleanup()
        lock.withLock {
            if !finished {
                finished = true
                stateContinuation.yield(.disconnected(.closed))
                stateContinuation.finish()
            }
        }
    }

    func trackShell(_ shell: OpenSSHShell) {
        lock.withLock { shells.append(shell) }
        Task.detached { [weak self, weak shell] in
            guard let shell else { return }
            _ = await shell.waitForExit()
            self?.untrackShell(shell)
        }
    }

    private func untrackShell(_ shell: OpenSSHShell) {
        lock.withLock {
            shells.removeAll { $0 === shell }
        }
    }

    func slaveText(_ result: CompletedProcess) -> String {
        String(data: result.stderr, encoding: .utf8) ?? ""
    }

    func isControlFailure(text: String) -> Bool {
        text.contains("Control socket connect")
            || (text.contains("ControlPath") && text.contains("No such file"))
    }

    private func startMonitor() {
        monitor = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { break }
                let aliveNow = self.lock.withLock { self.alive && !self.finished }
                guard aliveNow else { break }
                let check = try? await ProcessRunner.run(
                    path: self.configuration.sshPath,
                    arguments: SSHCommandBuilder.checkArguments(
                        sshPath: self.configuration.sshPath,
                        configFile: self.paths.slaveConfigFile,
                        controlSocket: self.paths.controlSocket, alias: "target"),
                    environment: self.lock.withLock { self.baseEnvironment },
                    timeout: 10)
                if check?.exitCode != 0 {
                    self.noteDeadMaster()
                    break
                }
            }
        }
    }

    func noteDeadMaster() {
        var continuation: AsyncStream<SSHConnectionState>.Continuation?
        lock.withLock {
            if alive && !finished {
                alive = false
                continuation = stateContinuation
            }
        }
        if continuation != nil {
            cleanup()
            lock.withLock {
                if !finished {
                    finished = true
                    stateContinuation.yield(.disconnected(.lost(.connectionLost)))
                    stateContinuation.finish()
                }
            }
        }
    }

    private func cleanup() {
        monitor?.cancel()
        monitor = nil
        OpenSSHConnection.markGone(paths.directory)
        let proc = lock.withLock { master }
        lock.withLock { master = nil }
        let tag = (configuration.stateDirectory as NSString).lastPathComponent
        if let proc, proc.isRunning {
            SSHDebugLog.log("cleanup-terminate pid=\(proc.pid)", tag: tag)
        }
        proc?.terminate()
        if let proc, proc.isRunning {
            SSHDebugLog.log("cleanup-kill pid=\(proc.pid)", tag: tag)
        }
        proc?.kill()
        if let proc {
            _ = proc.waitForExit(timeout: 2)
        }
        lock.withLock { server }?.stop()
        lock.withLock { server = nil }
        let running = lock.withLock { agents }
        lock.withLock { agents = [] }
        for agent in running {
            agent.stop()
        }
        let paths = paths
        try? FileManager.default.removeItem(atPath: paths.controlSocket)
        try? FileManager.default.removeItem(atPath: paths.askpassSocket)
        try? FileManager.default.removeItem(atPath: paths.configFile)
        try? FileManager.default.removeItem(atPath: paths.directory)
    }
}
