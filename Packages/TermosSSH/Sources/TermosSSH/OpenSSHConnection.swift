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
    var currentLease: RuntimeLease? { lock.withLock { lease } }
    var baseEnvironment: [String: String] = [:]
    var closing = false
    private struct Operation: Sendable {
        let cancel: @Sendable () -> Void
        let join: @Sendable () async -> Void
    }
    private var operations: [UUID: Operation] = [:]
    var lost = false
    var streams: [UUID: ExecStreamReference] = [:]
    let forwards = ForwardRegistry()
    private var controlSocketIdentity: (dev_t, ino_t)?
    let execGate: AsyncGate
    /// Runs after an exec passed its loss check and before the slave starts.
    var beforeSlaveLaunch: (@Sendable () -> Void)?
    var beforeShellLaunch: (@Sendable () async -> Void)?

    public var state: AsyncStream<SSHConnectionState> {
        stateStream
    }

    init(configuration: OpenSSHConfiguration, endpoint: SSHEndpoint) {
        self.configuration = configuration
        self.endpoint = endpoint
        self.execGate = AsyncGate(
            capacity: configuration.maxConcurrentExecs, maximumWaiting: configuration.maxQueuedExecs)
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

    func finishConnect() {
        var info = stat()
        if lstat(paths.controlSocket, &info) == 0 {
            lock.withLock { controlSocketIdentity = (info.st_dev, info.st_ino) }
        }
        startMonitor()
    }

    /// Positive evidence that the transport is gone: a master process we own
    /// has exited, or the control socket was removed or replaced. A slow or
    /// failed control request is not evidence.
    func transportLost() -> Bool {
        let (children, identity) = lock.withLock { (masters, controlSocketIdentity) }
        if children.contains(where: { !$0.isRunning }) { return true }
        guard let identity else { return false }
        var info = stat()
        if lstat(paths.controlSocket, &info) != 0 { return errno == ENOENT }
        return info.st_dev != identity.0 || info.st_ino != identity.1
    }

    func discard() async {
        await cleanup()
        stateContinuation.finish()
    }

    deinit {
        monitor?.cancel()
        stateContinuation.finish()
        let active = shells.compactMap { $0.value }
        let activeLease = currentLease
        Task.detached { [masters, activeLease] in
            for shell in active { await shell.close() }
            for proc in masters.reversed() { await proc.stop() }
            withExtendedLifetime(activeLease) {}
        }
    }

    public func exec(_ command: String, stdin: Data?, timeout: TimeInterval?) async throws
        -> ExecResult
    {
        guard !command.utf8.contains(0) else {
            throw SSHError.unknown(text: "Invalid command")
        }
        let interval = timeout ?? configuration.execTimeout
        guard interval.isFinite, interval > 0, interval <= 86400 else {
            throw SSHError.timedOut(endpoint: endpoint)
        }
        let deadline = ContinuousClock.now + .seconds(interval)
        return try await admitted { [self] in
            try await acquireExec(until: deadline)
            defer { execGate.release() }
            return try await runExec(command, stdin: stdin, deadline: deadline)
        }
    }

    func acquireExec(until deadline: ContinuousClock.Instant) async throws {
        do {
            try await execGate.acquire(until: deadline)
        } catch AsyncGate.AdmissionError.full {
            throw SSHError.execQueueFull
        } catch AsyncGate.AdmissionError.deadline {
            throw SSHError.timedOut(endpoint: endpoint)
        }
        if ContinuousClock.now >= deadline {
            execGate.release()
            throw SSHError.timedOut(endpoint: endpoint)
        }
    }

    /// With checkingCancellationAfter false, a value body returns after the
    /// caller was cancelled is still returned.
    func admitted<Value: Sendable>(
        checkingCancellationAfter: Bool = true, _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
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
            if checkingCancellationAfter { try Task.checkCancellation() }
            return value
        } catch {
            if lock.withLock({ lost }) { throw SSHError.connectionLost }
            if error is CancellationError { throw SSHError.cancelled }
            throw error
        }
    }

    private func runExec(_ command: String, stdin: Data?, deadline: ContinuousClock.Instant) async throws
        -> ExecResult
    {
        try Task.checkCancellation()
        guard let lease = currentLease else { throw SSHError.connectionLost }
        guard !transportLost() else {
            noteDeadMaster()
            throw SSHError.connectionLost
        }
        beforeSlaveLaunch?()
        let log = "x-" + UUID().uuidString + ".log"
        defer { unlink(paths.path(log)) }
        let argv = SSHCommandBuilder.execArguments(
            sshPath: configuration.sshPath, configFile: SSHConnectionPaths.slaveConfigName,
            controlSocket: SSHConnectionPaths.controlSocketName, alias: "target", log: log,
            command: command)
        let seconds = remainingSeconds(until: deadline)
        guard seconds > 0 else { throw SSHError.timedOut(endpoint: endpoint) }
        let limit = configuration.effectiveExecOutputLimit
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
            if transportLost() {
                noteDeadMaster()
                throw SSHError.connectionLost
            }
            // With -E the slave writes its own diagnostics to the log and the
            // remote command's stderr to the pipe, so an empty log means the
            // remote command produced the 255.
            if Self.hasDiagnostics(paths.path(log)) { throw SSHError.sessionFailed }
        }
        return ExecResult(
            stdout: result.stdout, stderr: result.stderr, exitStatus: result.exitCode)
    }

    static func hasDiagnostics(_ file: String) -> Bool {
        var info = stat()
        return lstat(file, &info) == 0 && info.st_size > 0
    }

    func remainingSeconds(until deadline: ContinuousClock.Instant) -> TimeInterval {
        let duration = ContinuousClock.now.duration(to: deadline).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }

    private var teardown: Task<Void, Never>?
    /// The longest close waits for an orderly teardown before it kills what
    /// remains and removes the runtime directory.
    var closeDeadline: Duration = .seconds(5)

    public func close() async {
        let task = shutdown(.closed)
        if await !Self.wait(for: task, upTo: lock.withLock { closeDeadline }) {
            forceTeardown(.closed)
        }
    }

    /// True when task finished within limit. Ignores the caller's
    /// cancellation, so close stays bounded and complete in a cancelled task.
    private static func wait(for task: Task<Void, Never>, upTo limit: Duration) async -> Bool {
        let outcome = FirstOutcome()
        return await withCheckedContinuation { continuation in
            outcome.set(continuation)
            let timer = Task.detached {
                try? await Task.sleep(for: limit)
                outcome.resolve(false)
            }
            Task.detached {
                await task.value
                timer.cancel()
                outcome.resolve(true)
            }
        }
    }

    /// Ends every process spawned in the runtime directory, removes the
    /// directory and publishes the disconnect while the orderly teardown
    /// may still be waiting for an operation.
    private func forceTeardown(_ reason: SSHDisconnectReason) {
        let (runtime, publish) = lock.withLock {
            defer { finished = true }
            return (lease, !finished)
        }
        forwards.close()
        runtime?.killSpawned()
        runtime?.removeDirectory()
        if publish {
            stateContinuation.yield(.disconnected(reason))
            stateContinuation.finish()
        }
    }

    private func shutdown(_ reason: SSHDisconnectReason) -> Task<Void, Never> {
        lock.withLock {
            if let teardown { return teardown }
            closing = true
            alive = false
            if case .lost = reason { lost = true }
            let pending = Array(operations.values)
            let active = shells.compactMap { $0.value }
            let running = Array(streams.values)
            let streamReason: SSHError = lost ? .connectionLost : .cancelled
            let task = Task.detached { [self] in
                forwards.close()
                for work in pending { work.cancel() }
                await withTaskGroup(of: Void.self) { group in
                    for shell in active { group.addTask { await shell.close() } }
                    for reference in running {
                        group.addTask {
                            if let stream = reference.value {
                                await stream.stop(streamReason)
                            } else {
                                _ = await reference.process.child.terminate()
                            }
                        }
                    }
                }
                for work in pending { await work.join() }
                await cleanup()
                // Yielding resumes the state consumer, which must not happen
                // under the connection lock.
                let publish = lock.withLock {
                    defer { finished = true }
                    return !finished
                }
                if publish {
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
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { return }
                if self.transportLost() {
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
        let runtime = lock.withLock {
            defer { lease = nil }
            return lease
        }
        // Operations that were cancelled but still hold the lease would keep
        // their processes and the directory alive.
        runtime?.killSpawned()
        runtime?.removeDirectory()
    }
}

/// Resumes one continuation with the first value it is given.
private final class FirstOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var early: Bool?

    func set(_ continuation: CheckedContinuation<Bool, Never>) {
        let value = lock.withLock { () -> Bool? in
            if let early { return early }
            self.continuation = continuation
            return nil
        }
        if let value { continuation.resume(returning: value) }
    }

    func resolve(_ value: Bool) {
        let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard early == nil else { return nil }
            early = value
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}
