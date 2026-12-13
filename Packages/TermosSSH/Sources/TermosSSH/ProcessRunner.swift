import Foundation
import TermosPTY

struct CompletedProcess: Sendable {
    var exitCode: Int32
    var stdout: Data
    var stderr: Data
}

/// Owns the reaping of one child. Ending a child is bounded: SIGTERM, then
/// after gracePeriod SIGKILL to the child and its process groups, then at
/// most reapPeriod of waiting before a background reaper takes over.
final class ChildStatus: @unchecked Sendable {
    static let gracePeriod: Duration = .milliseconds(400)
    static let reapPeriod: Duration = .seconds(1)

    let pid: pid_t
    private let lock = NSLock()
    private var status: Int32?
    private let identity: ProcessIdentity?

    init(_ pid: pid_t) {
        self.pid = pid
        identity = ProcessIdentity.lookup(pid)
    }

    func pollExit() -> Int32? {
        lock.withLock {
            if let status { return status }
            var raw: Int32 = 0
            let result = waitpid(pid, &raw, WNOHANG)
            if result == 0 || (result < 0 && errno == EINTR) { return nil }
            status = result < 0 ? -1 : (raw & 127 == 0 ? (raw >> 8) & 255 : 128 + (raw & 127))
            return status
        }
    }

    /// Sends SIGTERM unless the child is already reaped.
    func stop() {
        lock.withLock {
            if status == nil { Darwin.kill(pid, SIGTERM) }
        }
    }

    /// Suspends until the child exits without occupying a thread.
    func join() async -> Int32 {
        if let code = pollExit() { return code }
        return await withCheckedContinuation { continuation in
            ExitWatch(child: self, continuation: continuation).start()
        }
    }

    /// Returns nil if the child or its group outlives the shutdown deadline.
    func terminate() async -> Int32? {
        await Task.detached { [self] in
            if let code = completedGroup() { return code }
            signal(SIGTERM)
            if let code = await reap(within: Self.gracePeriod) { return code }
            signal(SIGKILL)
            if let code = await reap(within: Self.reapPeriod) { return code }
            Task.detached { _ = await self.join() }
            return nil
        }.value
    }

    func terminateBlocking() -> Int32? {
        if let code = completedGroup() { return code }
        signal(SIGTERM)
        if let code = reapBlocking(within: Self.gracePeriod) { return code }
        signal(SIGKILL)
        if let code = reapBlocking(within: Self.reapPeriod) { return code }
        Task.detached { _ = await self.join() }
        return nil
    }

    private var ownsGroup: Bool {
        guard let current = ProcessIdentity.lookup(pid) else { return true }
        return current == identity
    }

    private func completedGroup() -> Int32? {
        guard let code = pollExit() else { return nil }
        return !ownsGroup || termos_group_members(pid, 0, 0) == 0 ? code : nil
    }

    private func signal(_ signal: Int32) {
        lock.withLock {
            if ownsGroup { Darwin.kill(-pid, signal) }
            if status == nil { Darwin.kill(pid, signal) }
        }
    }

    private func reap(within period: Duration) async -> Int32? {
        let end = ContinuousClock.now + period
        while true {
            if let code = completedGroup() { return code }
            if ContinuousClock.now >= end { return nil }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func reapBlocking(within period: Duration) -> Int32? {
        let end = ContinuousClock.now + period
        while true {
            if let code = completedGroup() { return code }
            if ContinuousClock.now >= end { return nil }
            usleep(5000)
        }
    }

}

/// Resumes a join on the child's kqueue exit event. A slow timer covers an
/// exit that happened before the event source was registered.
private final class ExitWatch: @unchecked Sendable {
    private let child: ChildStatus
    private var continuation: CheckedContinuation<Int32, Never>?
    private let queue = DispatchQueue(label: "termos.ssh.exit")
    private let source: any DispatchSourceProcess
    private let timer: any DispatchSourceTimer

    init(child: ChildStatus, continuation: CheckedContinuation<Int32, Never>) {
        self.child = child
        self.continuation = continuation
        source = DispatchSource.makeProcessSource(identifier: child.pid, eventMask: .exit, queue: queue)
        timer = DispatchSource.makeTimerSource(queue: queue)
    }

    func start() {
        source.setEventHandler { self.check() }
        timer.setEventHandler { self.check() }
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(250))
        source.activate()
        timer.activate()
        queue.async { self.check() }
    }

    private func check() {
        guard let continuation, let code = child.pollExit() else { return }
        self.continuation = nil
        source.cancel()
        timer.cancel()
        continuation.resume(returning: code)
    }
}

final class SpawnedProcess: @unchecked Sendable {
    let child: ChildStatus
    var pid: Int32 { child.pid }
    var isRunning: Bool { child.pollExit() == nil }
    let input: FileHandle?
    let output: FileHandle?
    let errors: FileHandle?
    private let limit: Int
    private let lock = NSLock()
    private var diagnostic = Data()
    private var recording = true
    private var pump: Task<Void, Never>?
    private var drainDeadline: ContinuousClock.Instant?
    private var draining: Bool {
        lock.withLock { drainDeadline.map { ContinuousClock.now < $0 } ?? true }
    }
    var stderrText: String { lock.withLock { String(decoding: diagnostic, as: UTF8.self) } }

    init(
        path: String, arguments: [String], environment: [String: String]?,
        pipeStdout: Bool, pipeStderr: Bool, pipeStdin: Bool,
        outputLimit: Int = 65536, buffered: Bool = false, lease: RuntimeLease? = nil
    ) throws {
        // Supervised ssh processes resolve their relative socket and config
        // names against the connection directory.
        let directory = lease?.directory
        let failure = SSHError.unknown(text: "Could not launch process")
        termos_spawn_lock()
        defer { termos_spawn_unlock() }
        let pipes = [pipeStdin, pipeStdout, pipeStderr].map { $0 ? Pipe() : nil }
        for pipe in pipes.compactMap({ $0 }) {
            guard fcntl(pipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0,
                fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0
            else { throw failure }
        }
        input = pipes[0]?.fileHandleForWriting
        output = pipes[1]?.fileHandleForReading
        errors = pipes[2]?.fileHandleForReading
        limit = max(0, outputLimit)
        for handle in [input, output, errors].compactMap({ $0 }) {
            let fd = handle.fileDescriptor
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw failure }
        }
        if let input {
            guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw failure }
        }
        var actions: posix_spawn_file_actions_t?
        var attrs: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attrs) == 0 else { throw failure }
        defer { posix_spawnattr_destroy(&attrs) }
        // Each child leads its own process group so shutdown can signal
        // everything it started.
        // Ignored or blocked signals would otherwise survive exec and defeat
        // SIGTERM.
        var mask = sigset_t()
        var defaults = sigset_t()
        sigemptyset(&mask)
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK
            | POSIX_SPAWN_SETSIGDEF
        guard posix_spawnattr_setpgroup(&attrs, 0) == 0,
            posix_spawnattr_setsigmask(&attrs, &mask) == 0,
            posix_spawnattr_setsigdefault(&attrs, &defaults) == 0,
            posix_spawnattr_setflags(&attrs, Int16(flags)) == 0
        else {
            throw failure
        }
        if let directory {
            guard posix_spawn_file_actions_addchdir(&actions, directory) == 0 else { throw failure }
        }
        for (i, pipe) in pipes.enumerated() {
            let fd = Int32(i)
            if let pipe {
                let handle = i == 0 ? pipe.fileHandleForReading : pipe.fileHandleForWriting
                guard posix_spawn_file_actions_adddup2(&actions, handle.fileDescriptor, fd) == 0 else {
                    throw failure
                }
            } else {
                guard posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_RDWR, 0) == 0 else {
                    throw failure
                }
            }
        }
        if let lease {
            guard posix_spawn_file_actions_adddup2(&actions, lease.descriptor, 3) == 0 else {
                throw failure
            }
        }
        let args = arguments.first == path ? arguments : [path] + arguments
        let vars = (environment ?? ProcessInfo.processInfo.environment).map { "\($0.key)=\($0.value)" }
        guard !args.contains(where: { $0.utf8.contains(0) }) else { throw failure }
        var argv = args.map { strdup($0) } + [nil]
        var envp = vars.map { strdup($0) } + [nil]
        defer { for pointer in argv + envp { free(pointer) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attrs, &argv, &envp) == 0 else { throw failure }
        child = ChildStatus(pid)
        try? pipes[0]?.fileHandleForReading.close()
        try? pipes[1]?.fileHandleForWriting.close()
        try? pipes[2]?.fileHandleForWriting.close()
        if !buffered, let errors {
            pump = Task.detached { [weak self] in
                var buffer = [UInt8](repeating: 0, count: 16384)
                while !Task.isCancelled && self?.draining == true {
                    let n = Darwin.read(errors.fileDescriptor, &buffer, buffer.count)
                    if n > 0 {
                        self?.appendDiagnostic(buffer.prefix(n))
                    } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                        break
                    } else {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
            }
        }
    }

    private func appendDiagnostic(_ bytes: ArraySlice<UInt8>) {
        lock.withLock {
            guard recording else { return }
            diagnostic.append(contentsOf: bytes)
            if diagnostic.count > limit { diagnostic.removeFirst(diagnostic.count - limit) }
        }
    }

    func discardDiagnostics() {
        lock.withLock {
            recording = false
            diagnostic = Data()
        }
    }

    func closeInput() { try? input?.close() }

    func reportedPID() async throws -> pid_t {
        var pid: pid_t = 0
        let end = ContinuousClock.now + .seconds(5)
        while let output, ContinuousClock.now < end {
            let n = read(output.fileDescriptor, &pid, 4)
            if n == 4 && pid > 1 { return pid }
            guard n < 0 && (errno == EINTR || errno == EAGAIN) else { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw SSHError.unknown(text: "SSH supervisor failed")
    }

    /// Ends the process within ChildStatus bounds and drains its diagnostics.
    func finish() async {
        _ = await child.terminate()
        lock.withLock { drainDeadline = ContinuousClock.now + .seconds(1) }
        await pump?.value
    }

    func kill() { child.stop() }

    @discardableResult
    func waitForExit(timeout: TimeInterval = 5) -> Int32 {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let code = child.pollExit() { return code }
            usleep(10000)
        }
        return -1
    }

    deinit {
        pump?.cancel()
        if isRunning {
            Task.detached { [child] in _ = await child.terminate() }
        }
    }

    func communicate(
        _ data: Data, deadline: ContinuousClock.Instant, cancelled: @Sendable () -> Bool
    ) throws -> CompletedProcess {
        var offset = 0
        var streams = [output, errors]
        var results = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 32768)
        var writing = input
        var overflow = false
        while true {
            if cancelled() { throw SSHError.cancelled }
            if ContinuousClock.now >= deadline {
                throw SSHError.unknown(text: "Process timed out")
            }
            if let handle = writing, offset == data.count || overflow {
                try handle.close()
                writing = nil
            }
            var progress = false
            for i in streams.indices {
                guard let handle = streams[i] else { continue }
                let n = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
                if n > 0 {
                    // One budget covers both streams.
                    if n > limit - results[0].count - results[1].count {
                        overflow = true
                        child.stop()
                    } else {
                        results[i].append(contentsOf: buffer.prefix(n))
                    }
                    progress = true
                } else if n == 0 {
                    streams[i] = nil
                } else if errno != EINTR && errno != EAGAIN {
                    throw SSHError.unknown(text: "Pipe read failed")
                }
            }
            if let handle = writing, !overflow {
                let n = data.withUnsafeBytes {
                    Darwin.write(
                        handle.fileDescriptor, $0.baseAddress! + offset, min(16384, data.count - offset))
                }
                if n > 0 {
                    offset += n
                    progress = true
                } else if errno != EINTR && errno != EAGAIN {
                    throw SSHError.unknown(text: "Pipe write failed")
                }
            }
            if let code = child.pollExit(), streams.allSatisfy({ $0 == nil }) {
                guard !overflow else { throw SSHError.unknown(text: "Process exceeded output limit") }
                guard code >= 0, offset == data.count else {
                    throw SSHError.unknown(text: "Incomplete process I/O")
                }
                return CompletedProcess(exitCode: code, stdout: results[0], stderr: results[1])
            }
            if !progress {
                var fds = streams.compactMap {
                    $0.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
                }
                if let writing {
                    fds.append(pollfd(fd: writing.fileDescriptor, events: Int16(POLLOUT), revents: 0))
                }
                let count = nfds_t(fds.count)
                if count == 0 {
                    usleep(2000)
                } else if poll(&fds, count, 10) < 0 && errno != EINTR {
                    throw SSHError.unknown(text: "Pipe poll failed")
                }
            }
        }
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var value: Bool { lock.withLock { cancelled } }
}

enum ProcessRunner {
    /// Runs a short-lived process to completion. On timeout, cancellation or
    /// an I/O error the process is ended within ChildStatus bounds.
    static func run(
        path: String, arguments: [String], environment: [String: String]? = nil,
        stdin: Data? = nil, timeout: TimeInterval = 30,
        outputLimit: Int = 1_048_576, supervision: ChildSupervision? = nil,
        started: (@Sendable (Int32) -> Void)? = nil
    ) async throws -> CompletedProcess {
        guard timeout.isFinite, timeout > 0 else {
            throw SSHError.unknown(text: "Invalid timeout")
        }
        let flag = CancellationFlag()
        let deadline = ContinuousClock.now + .seconds(timeout)
        let result: CompletedProcess = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(
                        with: Result {
                            guard !flag.value else { throw SSHError.cancelled }
                            let argv = arguments.first == path ? arguments : [path] + arguments
                            let proc = try SpawnedProcess(
                                path: supervision?.helper ?? path,
                                arguments: supervision?.arguments(argv) ?? argv,
                                environment: environment,
                                pipeStdout: true, pipeStderr: true, pipeStdin: stdin != nil,
                                outputLimit: outputLimit, buffered: true, lease: supervision?.lease)
                            started?(proc.pid)
                            do {
                                let result = try proc.communicate(stdin ?? Data(), deadline: deadline) {
                                    flag.value
                                }
                                guard proc.child.terminateBlocking() != nil else {
                                    throw SSHError.unknown(text: "Process group did not exit")
                                }
                                return result
                            } catch {
                                _ = proc.child.terminateBlocking()
                                throw flag.value ? SSHError.cancelled : error
                            }
                        })
                }
            }
        } onCancel: {
            flag.cancel()
        }
        try Task.checkCancellation()
        return result
    }
}

struct ChildSupervision: Sendable {
    let helper: String
    let lease: RuntimeLease

    func arguments(_ argv: [String]) -> [String] {
        ["--supervise-io", String(getpid())] + argv
    }
}

final class SupervisedChild: Sendable {
    private let supervisor: SpawnedProcess
    let pid: pid_t
    let identity: ProcessIdentity
    var supervisorPID: pid_t { supervisor.pid }
    var isRunning: Bool { supervisor.isRunning && ProcessIdentity.lookup(pid) == identity }
    var stderrText: String { supervisor.stderrText }
    func discardDiagnostics() { supervisor.discardDiagnostics() }

    private init(_ supervisor: SpawnedProcess, identity: ProcessIdentity) {
        self.supervisor = supervisor
        self.identity = identity
        pid = identity.pid
    }

    static func launch(
        helper: String, argv: [String], environment: [String: String], lease: RuntimeLease
    ) async throws -> SupervisedChild {
        let proc = try start(helper: helper, argv: argv, environment: environment, lease: lease)
        return try await adopt(proc, lease: lease)
    }

    static func start(
        helper: String, argv: [String], environment: [String: String], lease: RuntimeLease
    ) throws -> SpawnedProcess {
        try SpawnedProcess(
            path: helper, arguments: ["--supervise", String(getpid())] + argv,
            environment: environment, pipeStdout: true, pipeStderr: true, pipeStdin: true, lease: lease)
    }

    static func adopt(_ proc: SpawnedProcess, lease: RuntimeLease) async throws -> SupervisedChild {
        do {
            let pid = try await proc.reportedPID()
            guard let identity = ProcessIdentity.lookup(pid), identity.parent == proc.pid else {
                throw SSHError.unknown(text: "Missing SSH child identity")
            }
            try lease.record(identity)
            return SupervisedChild(proc, identity: identity)
        } catch {
            proc.closeInput()
            await proc.finish()
            throw error
        }
    }

    /// Closes the supervisor's input, which asks it to end the child's
    /// process group, and escalates within ChildStatus bounds.
    func stop() async {
        supervisor.closeInput()
        await supervisor.finish()
    }

    deinit {
        supervisor.closeInput()
        if supervisor.isRunning {
            Task.detached { [supervisor] in await supervisor.finish() }
        }
    }
}
