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
    var paths: SSHConnectionPaths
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
    private var execTasks: [UUID: Task<ExecResult, Error>] = [:]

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

    func regeneratePaths() {
        paths = SSHConnectionPaths.make(
            stateDirectory: configuration.stateDirectory, endpoint: endpoint)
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

    public func exec(_ command: String, stdin: Data?, timeout: TimeInterval?) async throws
        -> ExecResult
    {
        guard lock.withLock({ alive && !finished && !closing }) else {
            throw SSHError.connectionLost
        }
        let task = Task<ExecResult, Error> {
            try await self.runExec(command, stdin: stdin, timeout: timeout)
        }
        let id = UUID()
        lock.withLock { execTasks[id] = task }
        defer { lock.withLock { execTasks.removeValue(forKey: id) } }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            throw SSHError.cancelled
        }
    }

    private func runExec(_ command: String, stdin: Data?, timeout: TimeInterval?) async throws
        -> ExecResult
    {
        try Task.checkCancellation()
        let argv = SSHCommandBuilder.execArguments(
            sshPath: configuration.sshPath, configFile: paths.slaveConfigFile,
            controlSocket: paths.controlSocket, alias: "target", command: command)
        let limit = configuration.execOutputLimit
        let result: CompletedProcess
        do {
            result = try await ProcessRunner.run(
                path: configuration.sshPath,
                arguments: argv,
                environment: baseEnvironment,
                stdin: stdin,
                timeout: timeout ?? configuration.execTimeout,
                outputLimit: limit)
        } catch is CancellationError {
            throw SSHError.cancelled
        } catch let error as SSHError {
            if case .unknown(let text) = error, text.contains("timed out") {
                throw SSHError.timedOut(endpoint: endpoint)
            }
            throw error
        }
        if result.exitCode == 255 {
            // A dead master surfaces as 255, sometimes with empty stderr, so
            // every 255 is confirmed against the master itself: a live master
            // means a genuine remote status, a dead one means transport loss.
            if await masterResponds() {
                return ExecResult(
                    stdout: result.stdout, stderr: result.stderr, exitStatus: result.exitCode)
            }
            noteDeadMaster()
            throw SSHError.connectionLost
        }
        SSHDebugLog.log(
            "exec exit=\(result.exitCode) out=\(result.stdout.count)B err=\(result.stderr.count)B cmd=\(command.utf8.count)B",
            tag: (configuration.stateDirectory as NSString).lastPathComponent)
        return ExecResult(
            stdout: result.stdout, stderr: result.stderr, exitStatus: result.exitCode)
    }

    /// Confirms master loss independently of the slave's stderr text, so a
    /// remote command exiting 255 with matching diagnostics is not mistaken
    /// for transport failure.
    private func masterResponds() async -> Bool {
        let check = try? await ProcessRunner.run(
            path: configuration.sshPath,
            arguments: SSHCommandBuilder.checkArguments(
                sshPath: configuration.sshPath, configFile: paths.slaveConfigFile,
                controlSocket: paths.controlSocket, alias: "target"),
            environment: baseEnvironment,
            timeout: 10)
        guard check?.exitCode == 0 else { return false }
        guard let pid = lock.withLock({ master })?.pid, pid > 0 else { return false }
        // `ssh -O check` reports `Master running (pid=1234)`; only our own
        // master counts as a live transport. The report may land on either
        // stream depending on the OpenSSH version.
        let text =
            (String(data: check?.stdout ?? Data(), encoding: .utf8) ?? "") + "\n"
            + (String(data: check?.stderr ?? Data(), encoding: .utf8) ?? "")
        return SSHCommandBuilder.checkOutputMatchesPid(text, pid: pid)
    }

    public func close() async {
        lock.withLock { closing = true }
        let inFlight = lock.withLock { Array(execTasks.values) }
        for task in inFlight {
            task.cancel()
        }
        for task in inFlight {
            _ = await task.result
        }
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

    private func startMonitor() {
        monitor = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { break }
                let aliveNow = self.lock.withLock {
                    self.alive && !self.finished && !self.closing
                }
                guard aliveNow else { break }
                let check = try? await ProcessRunner.run(
                    path: self.configuration.sshPath,
                    arguments: SSHCommandBuilder.checkArguments(
                        sshPath: self.configuration.sshPath,
                        configFile: self.paths.slaveConfigFile,
                        controlSocket: self.paths.controlSocket, alias: "target"),
                    environment: self.lock.withLock { self.baseEnvironment },
                    timeout: 10)
                let text =
                    (String(data: check?.stdout ?? Data(), encoding: .utf8) ?? "") + "\n"
                    + (String(data: check?.stderr ?? Data(), encoding: .utf8) ?? "")
                let pid = self.lock.withLock { self.master?.pid ?? -1 }
                if check?.exitCode != 0
                    || !SSHCommandBuilder.checkOutputMatchesPid(text, pid: pid)
                {
                    self.noteDeadMaster()
                    break
                }
            }
        }
    }

    func noteDeadMaster() {
        var continuation: AsyncStream<SSHConnectionState>.Continuation?
        lock.withLock {
            if alive && !finished && !closing {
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
