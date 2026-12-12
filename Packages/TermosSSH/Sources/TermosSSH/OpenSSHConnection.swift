import Foundation

public final class OpenSSHConnection: SSHConnection, @unchecked Sendable {
    var lease: RuntimeLease?
    let configuration: OpenSSHConfiguration
    let endpoint: SSHEndpoint
    var paths: SSHConnectionPaths
    let lock = NSLock()
    private let stateStream: AsyncStream<SSHConnectionState>
    private let stateContinuation: AsyncStream<SSHConnectionState>.Continuation
    var finished = false
    var alive = true
    private var monitor: Task<Void, Never>?
    var shells: [ShellReference] = []

    var masters: [SupervisedChild] = []
    var master: SupervisedChild? { lock.withLock { masters.last } }
    var baseEnvironment: [String: String] = [:]
    var closing = false
    private struct Operation: Sendable {
        let cancel: @Sendable () -> Void
        let join: @Sendable () async -> Void
    }
    private var operations: [UUID: Operation] = [:]
    private var lost = false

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

    func emit(_ value: SSHConnectionState) {
        let continuation = lock.withLock { finished ? nil : stateContinuation }
        continuation?.yield(value)
    }

    func finishConnect() { startMonitor() }

    func discard() async {
        await cleanup()
        stateContinuation.finish()
    }

    deinit {
        monitor?.cancel()
        stateContinuation.finish()
        let active = shells.compactMap { $0.value }
        Task.detached { [masters, lease] in
            for shell in active { await shell.close() }
            for proc in masters.reversed() { await proc.stop() }
            withExtendedLifetime(lease) {}
        }
    }

    public func exec(_ command: String, stdin: Data?, timeout: TimeInterval?) async throws
        -> ExecResult
    {
        guard !command.utf8.contains(0), !command.contains(where: { $0.isNewline }) else {
            throw SSHError.unknown(text: "Invalid command")
        }
        return try await admitted {
            try await self.runExec(command, stdin: stdin, timeout: timeout)
        }
    }

    func admitted<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) async throws
        -> Value
    {
        let id = UUID()
        let task = try lock.withLock {
            guard alive && !finished && !closing else { throw SSHError.connectionLost }
            let work = Task { try await body() }
            operations[id] = Operation(cancel: { work.cancel() }, join: { _ = await work.result })
            return work
        }
        defer { _ = lock.withLock { operations.removeValue(forKey: id) } }
        do {
            let value = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            return value
        } catch {
            if lock.withLock({ lost }) { throw SSHError.connectionLost }
            if error is CancellationError { throw SSHError.cancelled }
            throw error
        }
    }

    private func runExec(_ command: String, stdin: Data?, timeout: TimeInterval?) async throws
        -> ExecResult
    {
        try Task.checkCancellation()
        guard let lease else { throw SSHError.connectionLost }
        let interval = timeout ?? configuration.execTimeout
        guard interval.isFinite, interval > 0, interval <= 86400 else {
            throw SSHError.timedOut(endpoint: endpoint)
        }
        let end = ContinuousClock.now + .seconds(interval)
        guard await masterResponds(timeout: min(interval, 10)) else {
            if ContinuousClock.now >= end { throw SSHError.timedOut(endpoint: endpoint) }
            try Task.checkCancellation()
            noteDeadMaster()
            throw SSHError.connectionLost
        }
        let argv = SSHCommandBuilder.execArguments(
            sshPath: configuration.sshPath, configFile: SSHConnectionPaths.slaveConfigName,
            controlSocket: SSHConnectionPaths.controlSocketName, alias: "target", command: command)
        let seconds = remainingSeconds(until: end)
        guard seconds > 0 else { throw SSHError.timedOut(endpoint: endpoint) }
        let limit = configuration.execOutputLimit
        let result: CompletedProcess
        do {
            result = try await ProcessRunner.run(
                path: configuration.sshPath,
                arguments: argv,
                environment: baseEnvironment,
                stdin: stdin,
                timeout: seconds,
                outputLimit: limit,
                supervision: ChildSupervision(helper: configuration.askpassPath, lease: lease))
        } catch is CancellationError {
            throw SSHError.cancelled
        } catch let error as SSHError {
            if case .unknown(let text) = error, text.contains("timed out") {
                throw SSHError.timedOut(endpoint: endpoint)
            }
            throw error
        }
        if result.exitCode == 255 {
            guard master?.isRunning == true else {
                noteDeadMaster()
                throw SSHError.connectionLost
            }
            let remaining = remainingSeconds(until: end)
            guard remaining > 0 else { throw SSHError.timedOut(endpoint: endpoint) }
            if await masterResponds(timeout: min(remaining, 10)) {
                return ExecResult(
                    stdout: result.stdout, stderr: result.stderr, exitStatus: result.exitCode)
            }
            try Task.checkCancellation()
            if ContinuousClock.now >= end, master?.isRunning == true {
                throw SSHError.timedOut(endpoint: endpoint)
            }
            noteDeadMaster()
            throw SSHError.connectionLost
        }
        return ExecResult(
            stdout: result.stdout, stderr: result.stderr, exitStatus: result.exitCode)
    }

    private func remainingSeconds(until deadline: ContinuousClock.Instant) -> TimeInterval {
        let duration = ContinuousClock.now.duration(to: deadline).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }

    /// Confirms master loss independently of the slave's stderr text, so a
    /// remote command exiting 255 with matching diagnostics is not mistaken
    /// for transport failure.
    func masterResponds(timeout: TimeInterval = 10) async -> Bool {
        guard let lease else { return false }
        let check = try? await ProcessRunner.run(
            path: configuration.sshPath,
            arguments: SSHCommandBuilder.checkArguments(
                sshPath: configuration.sshPath, configFile: SSHConnectionPaths.slaveConfigName,
                controlSocket: SSHConnectionPaths.controlSocketName, alias: "target"),
            environment: baseEnvironment,
            timeout: timeout, supervision: ChildSupervision(helper: configuration.askpassPath, lease: lease))
        guard check?.exitCode == 0 else { return false }
        guard let master, master.isRunning else { return false }
        let pid = master.pid
        // `ssh -O check` reports `Master running (pid=1234)`; only our own
        // master counts as a live transport. The report may land on either
        // stream depending on the OpenSSH version.
        let text =
            (String(data: check?.stdout ?? Data(), encoding: .utf8) ?? "") + "\n"
            + (String(data: check?.stderr ?? Data(), encoding: .utf8) ?? "")
        return SSHCommandBuilder.checkOutputMatchesPid(text, pid: pid)
    }

    private var teardown: Task<Void, Never>?

    public func close() async { await shutdown(.closed).value }

    private func shutdown(_ reason: SSHDisconnectReason) -> Task<Void, Never> {
        lock.withLock {
            if let teardown { return teardown }
            closing = true
            alive = false
            if case .lost = reason { lost = true }
            let pending = Array(operations.values)
            let active = shells.compactMap { $0.value }
            let task = Task.detached { [self] in
                for work in pending { work.cancel() }
                for shell in active { await shell.close() }
                for work in pending { await work.join() }
                await cleanup()
                lock.withLock {
                    finished = true
                    stateContinuation.yield(.disconnected(reason))
                    stateContinuation.finish()
                }
            }
            teardown = task
            return task
        }
    }

    private func startMonitor() {
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                if !(await self.masterResponds()), !Task.isCancelled {
                    self.noteDeadMaster()
                    return
                }
            }
        }
    }

    func noteDeadMaster() { _ = shutdown(.lost(.connectionLost)) }

    private func cleanup() async {
        monitor?.cancel()
        await monitor?.value
        let children = lock.withLock {
            defer { masters.removeAll() }
            return masters
        }
        for child in children.reversed() { await child.stop() }
        lease = nil
    }
}
