import Foundation

final class OpenSSHExecStream: SSHExecStream, @unchecked Sendable {
    static let chunkSize = 65536

    let process: SpawnedProcess
    private let lock = NSLock()
    private let writeGate = AsyncGate(capacity: 1, maximumWaiting: 64)
    private var inputOpen: Bool
    private var ended = [false, false]
    private var reading = [false, false]
    private var waiters: [UUID: DescriptorWaiter] = [:]
    private var stopReason: SSHError?
    private var outcome: Result<Int32, SSHError>?
    private var exitWaiters: [UUID: CheckedContinuation<Result<Int32, SSHError>, Never>] = [:]
    /// Resumptions collected under the lock and run after it is released.
    /// Task.cancel holds the task's status lock while cancellation handlers
    /// run, and the handlers here take the stream lock, so resuming a
    /// continuation under the stream lock can deadlock.
    private var wakeups: [@Sendable () -> Void] = []

    var hasPendingWrite: Bool { lock.withLock { waiters.values.contains { $0.kind == .write } } }
    var queuedWriteCount: Int { writeGate.waitingCount }
    var isReadingStdout: Bool { lock.withLock { reading[0] } }
    var hasPendingReadAndStatus: Bool {
        lock.withLock { !exitWaiters.isEmpty && waiters.values.contains { $0.kind == .read } }
    }

    init(process: SpawnedProcess, classify: @escaping @Sendable (Int32) -> Result<Int32, SSHError>) {
        self.process = process
        inputOpen = process.input != nil
        Task.detached { [weak self, process] in
            let code = await process.child.join()
            let classified = classify(code)
            self?.locked {
                self?.closeInputLocked(reason: .unknown(text: "Exec input closed"))
                self?.resolveLocked(classified)
            }
        }
    }

    /// Runs body under the lock, then the wakeups it queued.
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        let value: T
        do {
            value = try body()
        } catch {
            let pending = takeWakeupsLocked()
            lock.unlock()
            for wake in pending { wake() }
            throw error
        }
        let pending = takeWakeupsLocked()
        lock.unlock()
        for wake in pending { wake() }
        return value
    }

    private func takeWakeupsLocked() -> [@Sendable () -> Void] {
        defer { wakeups.removeAll() }
        return wakeups
    }

    deinit {
        if process.isRunning {
            Task.detached { [process] in _ = await process.child.terminate() }
        }
    }

    private func resolveLocked(_ result: Result<Int32, SSHError>) {
        guard outcome == nil else { return }
        outcome = result
        for continuation in exitWaiters.values {
            wakeups.append { continuation.resume(returning: result) }
        }
        exitWaiters.removeAll()
    }

    func readStdout() async throws -> Data? { try await read(0) }

    func readStderr() async throws -> Data? { try await read(1) }

    private func read(_ index: Int) async throws -> Data? {
        let handle = index == 0 ? process.output : process.errors
        guard let handle else { return nil }
        try lock.withLock {
            guard !reading[index] else { throw SSHError.unknown(text: "Exec: concurrent read") }
            reading[index] = true
        }
        defer { lock.withLock { reading[index] = false } }
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        while true {
            if Task.isCancelled { throw SSHError.cancelled }
            let count = try lock.withLock {
                if let stopReason { throw stopReason }
                if ended[index] { return 0 }
                let n = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
                if n == 0 {
                    ended[index] = true
                    try? handle.close()
                } else if n < 0 && errno != EAGAIN && errno != EINTR {
                    ended[index] = true
                    try? handle.close()
                    throw SSHError.unknown(text: "Exec read failed")
                }
                return n
            }
            if count == 0 { return nil }
            if count > 0 { return Data(buffer.prefix(count)) }
            try await wait(.read) { handle.fileDescriptor }
        }
    }

    func write(_ data: Data) async throws {
        do {
            try await writeGate.withSlot { try await writeAll(data) }
        } catch AsyncGate.AdmissionError.full {
            throw SSHError.unknown(text: "Write queue full")
        } catch is CancellationError {
            throw SSHError.cancelled
        }
    }

    private func writeAll(_ data: Data) async throws {
        if Task.isCancelled { throw SSHError.cancelled }
        try lock.withLock {
            if let stopReason { throw stopReason }
            guard inputOpen else { throw SSHError.unknown(text: "Exec input closed") }
        }
        var offset = 0
        while offset < data.count {
            if Task.isCancelled { throw SSHError.cancelled }
            let count = try lock.withLock {
                if let stopReason { throw stopReason }
                guard inputOpen, let fd = process.input?.fileDescriptor else {
                    throw SSHError.unknown(text: "Exec input closed")
                }
                let n = data.withUnsafeBytes {
                    Darwin.write(fd, $0.baseAddress! + offset, min(Self.chunkSize, data.count - offset))
                }
                if n < 0 && errno != EAGAIN && errno != EINTR {
                    throw SSHError.unknown(text: "Exec input closed")
                }
                return n
            }
            if count > 0 {
                offset += count
            } else {
                try await wait(.write) { [self] in
                    guard inputOpen, let fd = process.input?.fileDescriptor else {
                        throw SSHError.unknown(text: "Exec input closed")
                    }
                    return fd
                }
            }
        }
    }

    /// descriptor runs under the stream lock, so the descriptor cannot be
    /// closed between lookup and the waiter taking its own copy.
    private func wait(_ kind: DescriptorWaiter.Kind, descriptor: () throws -> Int32) async throws {
        let waiter = DescriptorWaiter(kind)
        let id = UUID()
        defer { _ = lock.withLock { waiters.removeValue(forKey: id) } }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                do {
                    try lock.withLock {
                        if let stopReason { throw stopReason }
                        let fd = try descriptor()
                        waiters[id] = waiter
                        waiter.arm(fd: fd)
                    }
                    waiter.wait(continuation)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            waiter.finish(.failure(SSHError.cancelled))
        }
    }

    func closeInput() async {
        locked { closeInputLocked(reason: .unknown(text: "Exec input closed")) }
    }

    private func closeInputLocked(reason: SSHError) {
        guard inputOpen else { return }
        inputOpen = false
        // A waiter's descriptor copy would keep stdin open.
        let writers = waiters.values.filter { $0.kind == .write }
        wakeups.append { [process] in
            for waiter in writers { waiter.finish(.failure(reason)) }
            process.closeInput()
        }
    }

    func exitStatus() async throws -> Int32 {
        let id = UUID()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<Int32, SSHError>, Never>) in
                let early = lock.withLock { () -> Result<Int32, SSHError>? in
                    if let outcome { return outcome }
                    if Task.isCancelled { return .failure(.cancelled) }
                    exitWaiters[id] = continuation
                    return nil
                }
                if let early { continuation.resume(returning: early) }
            }
        } onCancel: {
            let continuation = lock.withLock { exitWaiters.removeValue(forKey: id) }
            continuation?.resume(returning: .failure(.cancelled))
        }
        return try result.get()
    }

    func cancel() async { await stop(.cancelled) }

    func stop(_ reason: SSHError) async {
        locked {
            guard stopReason == nil else { return }
            stopReason = reason
            resolveLocked(.failure(reason))
            closeInputLocked(reason: reason)
            let pending = Array(waiters.values)
            wakeups.append { for waiter in pending { waiter.finish(.failure(reason)) } }
            if !ended[0] { try? process.output?.close() }
            if !ended[1] { try? process.errors?.close() }
            ended = [true, true]
        }
        _ = await process.child.terminate()
    }
}

final class ExecStreamReference: Sendable {
    nonisolated(unsafe) weak var value: OpenSSHExecStream?
    let process: SpawnedProcess

    init(_ stream: OpenSSHExecStream) {
        value = stream
        process = stream.process
    }
}

extension OpenSSHConnection {
    public func execStream(_ command: String) async throws -> any SSHExecStream {
        guard !command.utf8.contains(0) else {
            throw SSHError.unknown(text: "Invalid command")
        }
        let log = "x-" + UUID().uuidString + ".log"
        let argv = SSHCommandBuilder.execArguments(
            sshPath: configuration.sshPath, configFile: SSHConnectionPaths.slaveConfigName,
            controlSocket: SSHConnectionPaths.controlSocketName, alias: "target", log: log,
            command: command)
        return try await openStream(arguments: argv, diagnosticsFile: log)
    }

    func openStream(arguments: [String], diagnosticsFile: String? = nil) async throws -> OpenSSHExecStream {
        let deadline = ContinuousClock.now + .seconds(configuration.execTimeout)
        return try await admitted { [self] in
            try await acquireExec(until: deadline)
            do {
                return try startStream(arguments: arguments, diagnosticsFile: diagnosticsFile)
            } catch {
                execGate.release()
                throw error
            }
        }
    }

    private func startStream(arguments: [String], diagnosticsFile: String?) throws -> OpenSSHExecStream {
        try Task.checkCancellation()
        guard !transportLost() else {
            noteDeadMaster()
            throw SSHError.connectionLost
        }
        beforeSlaveLaunch?()
        let logPath = diagnosticsFile.map { paths.path($0) }
        let id = UUID()
        do {
            return try lock.withLock {
                guard alive && !finished && !closing, let lease else { throw SSHError.connectionLost }
                let supervision = ChildSupervision(helper: configuration.askpassPath, lease: lease)
                let process = try SpawnedProcess(
                    path: supervision.helper, arguments: supervision.arguments(arguments),
                    environment: baseEnvironment, pipeStdout: true, pipeStderr: true, pipeStdin: true,
                    buffered: true, lease: lease)
                let stream = OpenSSHExecStream(process: process) { [self] code in
                    defer {
                        if let logPath { unlink(logPath) }
                        _ = lock.withLock { streams.removeValue(forKey: id) }
                        execGate.release()
                    }
                    if lock.withLock({ lost }) { return .failure(.connectionLost) }
                    guard code == 255 || logPath == nil else { return .success(code) }
                    if transportLost() {
                        noteDeadMaster()
                        return .failure(.connectionLost)
                    }
                    if let logPath, Self.hasDiagnostics(logPath) { return .failure(.sessionFailed) }
                    return .success(code)
                }
                streams[id] = ExecStreamReference(stream)
                return stream
            }
        } catch {
            if let logPath { unlink(logPath) }
            throw error
        }
    }
}
