import Foundation

/// Runs an executable with piped stdin, stdout and stderr as an SFTP channel.
/// Used with /usr/libexec/sftp-server in tests, and later with ssh -s sftp.
///
/// No call blocks a thread. close() ends the child within terminationGrace
/// plus two seconds: it closes stdin, sends SIGTERM to the child's process
/// group, then SIGKILL, and reaps the child. Releasing the last reference
/// ends the child the same way in the background. SIGPIPE is disabled on the
/// stdin descriptor only.
public final class ProcessSFTPChannel: SFTPChannel, @unchecked Sendable {
    private let engine: ProcessEngine
    private let lock = NSLock()
    private var closeTask: Task<Void, Never>?

    /// Parent side descriptors not yet closed. Zero once the channel is
    /// closed or released.
    var openDescriptors: DescriptorCount {
        engine.descriptors
    }

    /// Writes accepted but not yet fully in the pipe.
    var pendingWriteCount: Int {
        get async { await engine.pendingWriteCount() }
    }

    /// The child's process identifier.
    public var processIdentifier: Int32 {
        engine.pid
    }

    public init(
        executableURL: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil,
        terminationGrace: Duration = .seconds(1)
    ) throws {
        engine = try ProcessEngine(
            path: executableURL.path, arguments: arguments, environment: environment,
            directory: currentDirectoryURL?.path, grace: terminationGrace
        )
    }

    deinit {
        engine.abandon()
    }

    /// The last 8 KiB the child wrote to stderr. For ssh this holds the reason
    /// for a failed connection.
    public var standardErrorTail: String {
        engine.standardErrorTail
    }

    /// The exit code, or 128 plus the signal number, once the child has been
    /// reaped. Nil while it runs.
    public var exitStatus: Int32? {
        engine.exitStatus
    }

    /// Suspends until bytes arrive. Returns nil when the child closed stdout
    /// or the channel was closed. Cancelling the task ends the call with
    /// CancellationError and leaves the channel usable.
    public func read() async throws -> Data? {
        try await engine.read()
    }

    /// Returns after every byte reached the pipe. A write that has started
    /// cannot be cancelled, because a half written packet would corrupt the
    /// stream. close() ends a write that cannot finish.
    public func write(_ data: Data) async throws {
        try await engine.write(data)
    }

    public func close() async {
        let task: Task<Void, Never> = lock.withLock {
            if let closeTask {
                return closeTask
            }
            let created = Task.detached { [engine] in
                await engine.shutDown()
            }
            closeTask = created
            return created
        }
        await task.value
    }
}

final class DescriptorCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ value: Int) {
        self.value = value
    }

    var current: Int {
        lock.withLock { value }
    }

    func release() {
        lock.withLock { value -= 1 }
    }
}

private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.withLock { value }
    }

    func set() {
        lock.withLock { value = true }
    }
}

private final class ExitWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func finish(_ exited: Bool) {
        let taken: CheckedContinuation<Bool, Never>? = lock.withLock {
            let taken = continuation
            continuation = nil
            return taken
        }
        taken?.resume(returning: exited)
    }
}

private struct PendingWrite {
    var data: Data
    var offset: Int
    var continuation: CheckedContinuation<Void, Error>
}

private final class ProcessEngine: @unchecked Sendable {
    private static let readSize = 64 * 1024
    private static let stderrLimit = 8 * 1024
    private static let killWait: Duration = .seconds(2)

    private let queue = DispatchQueue(label: "com.termos.sftp.process")
    let pid: pid_t
    let descriptors = DescriptorCount(3)
    private let grace: Duration
    private let inputFD: Int32
    private let outputFD: Int32
    private let errorFD: Int32

    // Confined to queue.
    private var inputSource: (any DispatchSourceWrite)?
    private var outputSource: (any DispatchSourceRead)?
    private var errorSource: (any DispatchSourceRead)?
    private var exitSource: (any DispatchSourceProcess)?
    private var inputRunning = false
    private var outputRunning = false
    private var outputEnded = false
    private var closed = false
    private var reader: (flag: CancelFlag, continuation: CheckedContinuation<Data?, Error>)?
    private var writes: [PendingWrite] = []

    // Shared with other threads.
    private let state = NSLock()
    private var status: Int32?
    private var exitWaiters: [ExitWaiter] = []
    private var errorTail = Data()

    init(path: String, arguments: [String], environment: [String: String]?, directory: String?, grace: Duration) throws {
        self.grace = grace
        let input = try Self.makePipe(path)
        let output: (Int32, Int32)
        let error: (Int32, Int32)
        do {
            output = try Self.makePipe(path)
        } catch {
            close(input.0)
            close(input.1)
            throw error
        }
        do {
            error = try Self.makePipe(path)
        } catch {
            for fd in [input.0, input.1, output.0, output.1] {
                close(fd)
            }
            throw error
        }
        let parentEnds = [input.1, output.0, error.0]
        let childEnds = [input.0, output.1, error.1]
        func abort(_ failure: Error) -> Error {
            for fd in parentEnds + childEnds {
                close(fd)
            }
            return failure
        }
        for fd in parentEnds {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                throw abort(SFTPError.localFailure(path: path, code: errno))
            }
        }
        guard fcntl(input.1, F_SETNOSIGPIPE, 1) == 0 else {
            throw abort(SFTPError.localFailure(path: path, code: errno))
        }
        var spawned: pid_t = 0
        let result = Self.spawn(
            path: path, arguments: arguments, environment: environment, directory: directory,
            stdin: input.0, stdout: output.1, stderr: error.1, pid: &spawned
        )
        guard result == 0 else {
            throw abort(SFTPError.localFailure(path: path, code: result))
        }
        for fd in childEnds {
            close(fd)
        }
        pid = spawned
        inputFD = input.1
        outputFD = output.0
        errorFD = error.0
        queue.async { [self] in
            startSources()
        }
    }

    private static func makePipe(_ path: String) throws -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            throw SFTPError.localFailure(path: path, code: errno)
        }
        // Keep the descriptors above 2 so the child's dup2 onto 0, 1 and 2
        // cannot be a no-op that leaves close-on-exec set.
        var moved: [Int32] = []
        for fd in fds {
            let high = fcntl(fd, F_DUPFD_CLOEXEC, 3)
            close(fd)
            guard high >= 0 else {
                let code = errno
                moved.forEach { close($0) }
                throw SFTPError.localFailure(path: path, code: code)
            }
            moved.append(high)
        }
        return (moved[0], moved[1])
    }

    private static func spawn(
        path: String, arguments: [String], environment: [String: String]?, directory: String?,
        stdin: Int32, stdout: Int32, stderr: Int32, pid: inout pid_t
    ) -> Int32 {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return ENOMEM }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return ENOMEM }
        defer { posix_spawnattr_destroy(&attributes) }
        var mask = sigset_t()
        var defaults = sigset_t()
        sigemptyset(&mask)
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        // The child leads its own process group so shutdown reaches what it
        // starts. Signal defaults and an empty mask keep an ignored SIGTERM
        // of the app from reaching the child.
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK
            | POSIX_SPAWN_SETSIGDEF
        let setup =
            posix_spawnattr_setpgroup(&attributes, 0)
            | posix_spawnattr_setsigmask(&attributes, &mask)
            | posix_spawnattr_setsigdefault(&attributes, &defaults)
            | posix_spawnattr_setflags(&attributes, Int16(flags))
            | posix_spawn_file_actions_adddup2(&actions, stdin, 0)
            | posix_spawn_file_actions_adddup2(&actions, stdout, 1)
            | posix_spawn_file_actions_adddup2(&actions, stderr, 2)
        guard setup == 0 else { return EINVAL }
        if let directory {
            guard posix_spawn_file_actions_addchdir(&actions, directory) == 0 else { return EINVAL }
        }
        let argv = [path] + arguments
        guard !argv.contains(where: { $0.utf8.contains(0) }) else { return EINVAL }
        var cArguments: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        defer { cArguments.forEach { free($0) } }
        if let environment {
            var cEnvironment: [UnsafeMutablePointer<CChar>?] =
                environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer { cEnvironment.forEach { free($0) } }
            return posix_spawn(&pid, path, &actions, &attributes, &cArguments, &cEnvironment)
        }
        return posix_spawn(&pid, path, &actions, &attributes, &cArguments, environ)
    }

    // MARK: sources

    private func startSources() {
        let output = DispatchSource.makeReadSource(fileDescriptor: outputFD, queue: queue)
        output.setEventHandler { [self] in outputReady() }
        output.setCancelHandler { [outputFD, descriptors] in
            close(outputFD)
            descriptors.release()
        }
        outputSource = output
        output.activate()
        output.suspend()

        let input = DispatchSource.makeWriteSource(fileDescriptor: inputFD, queue: queue)
        input.setEventHandler { [self] in drainWrites() }
        input.setCancelHandler { [inputFD, descriptors] in
            close(inputFD)
            descriptors.release()
        }
        inputSource = input
        input.activate()
        input.suspend()

        let errors = DispatchSource.makeReadSource(fileDescriptor: errorFD, queue: queue)
        errors.setEventHandler { [self] in errorReady() }
        errors.setCancelHandler { [errorFD, descriptors] in
            close(errorFD)
            descriptors.release()
        }
        errorSource = errors
        errors.activate()

        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        exit.setEventHandler { [self] in reap() }
        exitSource = exit
        exit.activate()
        reap()
        if closed {
            releaseSources()
        }
    }

    private func setOutputRunning(_ wanted: Bool) {
        guard let outputSource, wanted != outputRunning else { return }
        outputRunning = wanted
        wanted ? outputSource.resume() : outputSource.suspend()
    }

    private func setInputRunning(_ wanted: Bool) {
        guard let inputSource, wanted != inputRunning else { return }
        inputRunning = wanted
        wanted ? inputSource.resume() : inputSource.suspend()
    }

    private func cancel(_ source: (any DispatchSourceProtocol)?, running: Bool) {
        guard let source else { return }
        if !running {
            source.resume()
        }
        source.cancel()
    }

    private func releaseSources() {
        cancel(inputSource, running: inputRunning)
        cancel(outputSource, running: outputRunning)
        cancel(errorSource, running: true)
        inputSource = nil
        outputSource = nil
        errorSource = nil
        inputRunning = true
        outputRunning = true
    }

    // MARK: reading

    func read() async throws -> Data? {
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                queue.async { [self] in
                    if flag.isSet {
                        continuation.resume(throwing: CancellationError())
                    } else if closed || outputEnded {
                        continuation.resume(returning: nil)
                    } else if reader != nil {
                        continuation.resume(throwing: SFTPError.unexpectedResponse)
                    } else {
                        reader = (flag, continuation)
                        setOutputRunning(true)
                    }
                }
            }
        } onCancel: {
            flag.set()
            queue.async { [self] in
                guard let current = reader, current.flag === flag else { return }
                reader = nil
                setOutputRunning(false)
                current.continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func outputReady() {
        var buffer = [UInt8](repeating: 0, count: Self.readSize)
        let count = Darwin.read(outputFD, &buffer, buffer.count)
        if count < 0, errno == EAGAIN || errno == EINTR {
            return
        }
        guard let current = reader else {
            setOutputRunning(false)
            return
        }
        reader = nil
        setOutputRunning(false)
        if count > 0 {
            current.continuation.resume(returning: Data(buffer[0..<count]))
        } else {
            outputEnded = true
            current.continuation.resume(returning: nil)
        }
    }

    private func errorReady() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(errorFD, &buffer, buffer.count)
        if count < 0, errno == EAGAIN || errno == EINTR {
            return
        }
        if count <= 0 {
            cancel(errorSource, running: true)
            errorSource = nil
            return
        }
        state.withLock {
            errorTail.append(contentsOf: buffer[0..<count])
            if errorTail.count > Self.stderrLimit {
                errorTail = Data(errorTail.suffix(Self.stderrLimit))
            }
        }
    }

    private func drainErrors() {
        while errorSource != nil {
            let before = state.withLock { errorTail.count }
            errorReady()
            if state.withLock({ errorTail.count }) == before {
                return
            }
        }
    }

    var standardErrorTail: String {
        state.withLock { String(decoding: errorTail, as: UTF8.self) }
    }

    // MARK: writing

    func pendingWriteCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: writes.count)
            }
        }
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                if closed {
                    continuation.resume(throwing: SFTPError.closed)
                    return
                }
                writes.append(PendingWrite(data: data, offset: 0, continuation: continuation))
                drainWrites()
            }
        }
    }

    private func drainWrites() {
        while !writes.isEmpty {
            let total = writes[0].data.count
            var failure: Int32?
            while writes[0].offset < total {
                let offset = writes[0].offset
                let count = writes[0].data.withUnsafeBytes { bytes in
                    Darwin.write(inputFD, bytes.baseAddress!.advanced(by: offset), total - offset)
                }
                if count > 0 {
                    writes[0].offset += count
                } else if count < 0, errno == EINTR {
                    continue
                } else if count < 0, errno == EAGAIN {
                    setInputRunning(true)
                    return
                } else {
                    failure = count < 0 ? errno : EPIPE
                    break
                }
            }
            if failure != nil {
                let failed = writes
                writes = []
                setInputRunning(false)
                for write in failed {
                    write.continuation.resume(throwing: SFTPError.connectionLost)
                }
                return
            }
            writes.removeFirst().continuation.resume()
        }
        setInputRunning(false)
    }

    // MARK: child

    var exitStatus: Int32? {
        state.withLock { status }
    }

    private func reap() {
        let waiters: [ExitWaiter] = state.withLock {
            guard status == nil else { return [] }
            var raw: Int32 = 0
            let result = waitpid(pid, &raw, WNOHANG)
            if result == 0 || (result < 0 && errno == EINTR) {
                return []
            }
            if result < 0 {
                status = -1
            } else if raw & 0x7f == 0 {
                status = (raw >> 8) & 0xff
            } else {
                status = 128 + (raw & 0x7f)
            }
            let taken = exitWaiters
            exitWaiters = []
            return taken
        }
        if !waiters.isEmpty || exitStatus != nil {
            exitSource?.cancel()
            exitSource = nil
        }
        for waiter in waiters {
            waiter.finish(true)
        }
    }

    private func signal(_ number: Int32) {
        state.withLock {
            guard status == nil else { return }
            kill(-pid, number)
            kill(pid, number)
        }
    }

    private func waitForExit(within timeout: Duration) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let waiter = ExitWaiter(continuation)
            let done = state.withLock { () -> Bool in
                if status != nil {
                    return true
                }
                exitWaiters.append(waiter)
                return false
            }
            if done {
                waiter.finish(true)
                return
            }
            queue.asyncAfter(deadline: .now() + timeout.seconds) {
                waiter.finish(false)
            }
            queue.async { [self] in
                reap()
            }
        }
    }

    func shutDown() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                endIO()
                continuation.resume()
            }
        }
        if exitStatus == nil {
            signal(SIGTERM)
            if !(await waitForExit(within: grace)) {
                signal(SIGKILL)
                _ = await waitForExit(within: Self.killWait)
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                drainErrors()
                releaseSources()
                continuation.resume()
            }
        }
    }

    private func endIO() {
        closed = true
        if let current = reader {
            reader = nil
            current.continuation.resume(returning: nil)
        }
        let failed = writes
        writes = []
        for write in failed {
            write.continuation.resume(throwing: SFTPError.closed)
        }
        cancel(inputSource, running: inputRunning)
        inputSource = nil
        inputRunning = true
    }

    /// For a channel that is released without close().
    func abandon() {
        queue.async { [self] in
            endIO()
            releaseSources()
            let grace = self.grace
            signal(SIGTERM)
            queue.asyncAfter(deadline: .now() + grace.seconds) { [self] in
                signal(SIGKILL)
            }
        }
    }
}

extension Duration {
    fileprivate var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
