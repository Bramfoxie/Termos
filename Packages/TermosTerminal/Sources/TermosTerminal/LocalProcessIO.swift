import Darwin
import Foundation
import SwiftTerm
import TermosTerminalPTY

/// Failures from launching the local process.
public enum LocalProcessError: Error, Sendable {
    case spawnFailed(errno: Int32)
}

/// A `TerminalIO` that runs a local command under a PTY.
///
/// Used for tests, previews and benchmarks. Production SSH sessions adapt
/// their shell to `TerminalIO` instead.
///
/// Pull based: `read` takes from a 1 MiB stage fed by PTY reads, and a full
/// stage suspends PTY reads until the reader catches up. While reads are
/// suspended the child throttles on a full kernel buffer instead of this
/// process accumulating memory.
public final class LocalProcessIO: TerminalIO, @unchecked Sendable {
    /// Bytes the stage holds before they reach `read`.
    private static let stageCapBytes = 1 << 20
    /// Bytes read per event before yielding back to the queue.
    private static let readBudgetBytes = 1 << 20

    private let bridge: StreamBridge
    private let gate = ReadGate()
    private let ioQueue = DispatchQueue(label: "com.termos.terminal.localprocess.io", qos: .userInitiated)
    private let ioKey = DispatchSpecificKey<Void>()
    private let writeQueue = DispatchQueue(label: "com.termos.terminal.localprocess.write")
    private let state = NSLock()
    private var readSource: DispatchSourceRead?
    private var readFD: Int32 = -1
    private var writeFD: Int32 = -1
    private var childPID: pid_t = -1
    private var writeValid = false
    private var closed = false
    private var cols: Int
    private var rows: Int
    private var _exitCode: Int32?
    private var _exited = false

    /// The child exit status once reaped, nil while it runs.
    public var exitCode: Int32? {
        state.withLock { _exitCode }
    }

    /// False once the reaper has collected the child.
    public var isRunning: Bool {
        state.withLock { !_exited }
    }

    /// Launches `executable` under a PTY sized `cols` by `rows`.
    ///
    /// A nil environment inherits `Terminal.getEnvironmentVariables` with
    /// `xterm-256color`, the same defaults SwiftTerm uses for local shells.
    public init(
        executable: String = "/bin/bash",
        args: [String] = [],
        environment: [String]? = nil,
        currentDirectory: String? = nil,
        cols: Int = 80,
        rows: Int = 24
    ) throws {
        self.cols = cols
        self.rows = rows
        let gate = gate
        let bridge = StreamBridge(cap: Self.stageCapBytes) { full in
            gate.setFull(full)
        }
        self.bridge = bridge
        ioQueue.setSpecific(key: ioKey, value: ())

        let env = environment ?? Terminal.getEnvironmentVariables(termName: "xterm-256color")
        var master: Int32 = -1
        var pid: pid_t = -1
        let rc = withCStrings([executable] + args) { argv in
            withCStrings(env) { envp in
                withCStringOrNil(currentDirectory) { cwd in
                    tterm_pty_spawn(executable, argv, envp, cwd, Int32(rows), Int32(cols), &master, &pid)
                }
            }
        }
        guard rc == 0 else {
            throw LocalProcessError.spawnFailed(errno: errno)
        }
        let writer = Darwin.dup(master)
        guard writer >= 0 else {
            let savedErrno = errno
            // The child already exists: kill and reap it so a failed init
            // cannot leak a running process holding the master open.
            Darwin.kill(pid, SIGKILL)
            Darwin.close(master)
            Thread.detachNewThread {
                var status: Int32 = 0
                while Darwin.waitpid(pid, &status, 0) < 0, errno == EINTR {}
            }
            throw LocalProcessError.spawnFailed(errno: savedErrno)
        }
        // The writer shares the master's open file description, so it needs
        // its own close-on-exec flag: without it a later child spawned from
        // this process would inherit another tab's master.
        let writerFlags = Darwin.fcntl(writer, F_GETFD)
        if writerFlags >= 0 {
            _ = Darwin.fcntl(writer, F_SETFD, writerFlags | FD_CLOEXEC)
        }
        state.withLock {
            self.readFD = master
            self.childPID = pid
            self.writeFD = writer
            self.writeValid = true
        }
        _ = Darwin.fcntl(master, F_SETFL, Darwin.fcntl(master, F_GETFL, 0) | O_NONBLOCK)
        startReads(fd: master)
        startReaper(pid: pid)
    }

    deinit {
        gate.invalidate()
        let (source, writeFD, pid, alive): (DispatchSourceRead?, Int32, pid_t, Bool) = state.withLock {
            let source = readSource
            readSource = nil
            // The read descriptor closes in the source's cancel handler,
            // never here: closing it while a pending event still references
            // it would let the number be reused out from under the source.
            readFD = -1
            let writeFD = self.writeFD
            self.writeFD = -1
            let pid = childPID
            childPID = -1
            // A reaped PID can be recycled by the system, so only a child
            // that has not exited may ever be signalled.
            return (source, writeFD, pid, !_exited)
        }
        if let source { source.cancel() }
        if writeFD >= 0 { Darwin.close(writeFD) }
        if alive, pid > 0 { Darwin.kill(pid, SIGKILL) }
        bridge.finish()
    }

    /// Takes the next output chunk, suspends while none is available, and
    /// returns nil once the child has exited and its output is drained.
    public func read() async throws -> Data? {
        try await bridge.next()
    }

    public func write(_ data: Data) {
        guard !data.isEmpty else { return }
        writeQueue.async { [weak self] in
            guard let self else { return }
            let (fd, valid) = self.state.withLock { (self.writeFD, self.writeValid) }
            guard valid, fd >= 0 else { return }
            data.withUnsafeBytes { raw in
                var ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                var left = raw.count
                while left > 0, self.state.withLock({ self.writeValid }) {
                    let n = Darwin.write(fd, ptr, left)
                    if n > 0 {
                        ptr += n
                        left -= n
                        continue
                    }
                    if n == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
                        break
                    }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        _ = Darwin.poll(&pfd, 1, 100)
                    }
                }
            }
        }
    }

    public func resize(cols: Int, rows: Int) {
        state.withLock {
            self.cols = cols
            self.rows = rows
            if readFD >= 0 {
                _ = tterm_pty_set_size(readFD, Int32(rows), Int32(cols))
            }
        }
    }

    public func close() {
        let already = state.withLock { () -> Bool in
            let was = closed
            closed = true
            return was
        }
        guard !already else { return }
        onIOQueue {
            teardownReads()
        }
        // Invalidate synchronously, but close the descriptor on the write
        // queue behind any in-flight write: the in-flight write observes the
        // invalid flag on its next check and stops, so nothing here waits on
        // a backpressured writer and shutdown cannot wedge behind it.
        // Queued writes after this point are dropped.
        state.withLock {
            writeValid = false
        }
        writeQueue.async { [weak self] in
            guard let self else { return }
            let fd: Int32 = self.state.withLock {
                let fd = self.writeFD
                self.writeFD = -1
                return fd
            }
            if fd >= 0 {
                Darwin.close(fd)
            }
        }
        let pid = state.withLock { _exited ? pid_t(-1) : childPID }
        if pid > 0 {
            Darwin.kill(pid, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                // Re-check under the same lock that the reaper updates: a
                // reaped PID is never signalled, even if the number was
                // recycled for an unrelated process.
                let target = self.state.withLock { self._exited ? pid_t(-1) : self.childPID }
                if target > 0 { Darwin.kill(target, SIGKILL) }
            }
        }
        bridge.finish()
    }

    private func onIOQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: ioKey) != nil {
            body()
        } else {
            ioQueue.sync(execute: body)
        }
    }

    private func startReads(fd: Int32) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.handleReads(fd: fd)
        }
        // The descriptor closes here, after cancellation completes, so the
        // number cannot be reused while a pending event still names it.
        source.setCancelHandler {
            Darwin.close(fd)
        }
        state.withLock { readSource = source }
        gate.attach(source: source)
        source.resume()
    }

    private func handleReads(fd: Int32) {
        var chunk = Data()
        chunk.reserveCapacity(Self.readBudgetBytes)
        var budget = Self.readBudgetBytes
        var eof = false
        var atom = [UInt8](repeating: 0, count: 1 << 16)
        while budget > 0 {
            let n = atom.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress!, min(raw.count, budget))
            }
            if n > 0 {
                chunk.append(contentsOf: atom.prefix(n))
                budget -= n
            } else if n == 0 {
                eof = true
                break
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else {
                eof = true
                break
            }
        }
        if !chunk.isEmpty {
            bridge.push(chunk)
        }
        if eof {
            teardownReads()
            bridge.finish()
        }
    }

    private func teardownReads() {
        gate.invalidate()
        // Only cancellation here: the descriptor closes in the cancel
        // handler once no event can reference it.
        let source: DispatchSourceRead? = state.withLock {
            let source = readSource
            readSource = nil
            readFD = -1
            return source
        }
        if let source { source.cancel() }
    }

    private func startReaper(pid: pid_t) {
        Thread.detachNewThread { [weak self, bridge] in
            var status: Int32 = 0
            // Interrupted waits retry: a signal must not leave the child
            // unreaped with its PID still eligible for signalling.
            // Any other error ends the wait; exactly one reaper owns this PID.
            var result = Darwin.waitpid(pid, &status, 0)
            while result < 0, errno == EINTR {
                result = Darwin.waitpid(pid, &status, 0)
            }
            var code: Int32?
            if result == pid, (status & 0x7F) == 0 {
                code = (status >> 8) & 0xFF
            }
            if let self {
                self.state.withLock {
                    self._exitCode = code
                    self._exited = true
                }
            }
            bridge.finish()
        }
    }
}

/// Suspends PTY reads while the output stage is full.
///
/// All state changes under one lock, and suspend and resume calls balance
/// through the `suspended` flag. `DispatchSource` suspend and resume are safe
/// to call from any thread.
private final class ReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var full = false
    private var suspended = false
    private var invalidated = false
    private weak var source: DispatchSourceRead?

    func attach(source: DispatchSourceRead) {
        lock.withLock {
            self.source = source
            apply()
        }
    }

    /// Releases the source, resuming it first so a later cancel never
    /// releases a suspended object. Later calls change nothing.
    func invalidate() {
        lock.withLock {
            invalidated = true
            if suspended {
                suspended = false
                source?.resume()
            }
            source = nil
        }
    }

    func setFull(_ full: Bool) {
        lock.withLock {
            if self.full != full {
                self.full = full
                apply()
            }
        }
    }

    private func apply() {
        guard !invalidated else { return }
        if full, !suspended {
            suspended = true
            source?.suspend()
        } else if !full, suspended {
            suspended = false
            source?.resume()
        }
    }
}

/// Bounded handoff between the PTY read handler and the `output` stream.
///
/// Pushes run synchronously on the read queue, so the hot path creates no
/// tasks and takes no actor hops. One producer task drains the queue into
/// the stream. Full and drained below half report through `onFull`, which
/// suspends and resumes PTY reads. Bytes are never dropped, only delayed.
private final class StreamBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Data] = []
    private var pendingBytes = 0
    private var taker: CheckedContinuation<Data?, any Error>?
    private var finished = false
    private var full = false
    let cap: Int
    let onFull: @Sendable (Bool) -> Void

    init(cap: Int, onFull: @escaping @Sendable (Bool) -> Void) {
        self.cap = cap
        self.onFull = onFull
    }

    func push(_ data: Data) {
        var direct: CheckedContinuation<Data?, any Error>?
        lock.withLock {
            guard !finished, !data.isEmpty else { return }
            if let waiting = taker {
                taker = nil
                direct = waiting
            } else {
                pending.append(data)
                pendingBytes += data.count
                if !full, pendingBytes >= cap {
                    full = true
                    // Reported here, under the same lock that flips the flag,
                    // so a concurrent drain cannot invert suspend and resume.
                    onFull(true)
                }
            }
        }
        direct?.resume(returning: data)
    }

    func next() async throws -> Data? {
        try Task.checkCancellation()
        var immediate: Data?
        var parked = false
        lock.withLock {
            if !pending.isEmpty {
                immediate = pending.removeFirst()
                pendingBytes -= immediate!.count
                if full, pendingBytes < cap / 2 {
                    full = false
                    // Reported here, under the same lock that flips the flag,
                    // so a concurrent push cannot invert resume and suspend.
                    onFull(false)
                }
            } else {
                parked = !finished
            }
        }
        if let immediate {
            return immediate
        }
        if !parked {
            return nil
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var resumeNow: Data?
                var resumeDone = false
                var cancelled = false
                lock.withLock {
                    if !pending.isEmpty {
                        resumeNow = pending.removeFirst()
                        pendingBytes -= resumeNow!.count
                        if full, pendingBytes < cap / 2 {
                            full = false
                            onFull(false)
                        }
                    } else if finished {
                        resumeDone = true
                    } else {
                        taker = continuation
                        cancelled = Task.isCancelled
                        if cancelled {
                            taker = nil
                        }
                    }
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                } else if resumeNow != nil || resumeDone {
                    continuation.resume(returning: resumeNow)
                }
            }
        } onCancel: { [weak self] in
            // A parked read ends here instead of staying parked forever.
            // Each side takes the taker under the lock, exactly once.
            guard let self else { return }
            let waiting = lock.withLock { () -> CheckedContinuation<Data?, any Error>? in
                let waiting = taker
                taker = nil
                return waiting
            }
            waiting?.resume(throwing: CancellationError())
        }
    }

    func finish() {
        var waiting: CheckedContinuation<Data?, any Error>?
        lock.withLock {
            guard !finished else { return }
            finished = true
            waiting = taker
            taker = nil
            // Pending bytes stay queued; next() drains them before reporting
            // end of stream, so EOF never loses output.
            full = false
        }
        waiting?.resume(returning: nil)
    }
}

private func withCStrings<R>(_ values: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> R) -> R {
    var owned: [UnsafeMutablePointer<CChar>?] = values.map { $0.withCString { strdup($0) } }
    owned.append(nil)
    defer { owned.compactMap { $0 }.forEach { free($0) } }
    return body(owned)
}

private func withCStringOrNil<R>(_ value: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let value else { return body(nil) }
    return value.withCString { body($0) }
}
