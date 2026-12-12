import Foundation
import TermosPTY

public final class OpenSSHShell: SSHShell, @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private let child: ChildStatus
    private var closed = false
    var hasPendingRead: Bool { lock.withLock { inFlightRead } }
    var ownsDescriptor: Bool { lock.withLock { !closed } }
    private var inFlightRead = false
    private var readWaiter: PTYReadWaiter?
    private let exitTask: Task<Int32, Never>

    init(
        argv: [String], environment: [String: String], cols: Int, rows: Int,
        supervision: ChildSupervision? = nil
    ) throws {
        guard (1...65535).contains(cols), (1...65535).contains(rows),
            !argv.isEmpty, !argv.contains(where: { $0.utf8.contains(0) })
        else {
            throw SSHError.unknown(text: "Invalid shell arguments")
        }
        let launch = supervision.map { [$0.helper] + $0.arguments(argv) } ?? argv
        var args: [UnsafeMutablePointer<CChar>?] = launch.map { strdup($0) }
        args.append(nil)
        var env: [UnsafeMutablePointer<CChar>?] = environment.map { key, value in
            strdup("\(key)=\(value)")
        }
        env.append(nil)
        var master: Int32 = -1
        let directory = supervision.map { strdup($0.lease.directory) } ?? nil
        defer { free(directory) }
        let child = args.withUnsafeMutableBufferPointer { argvBuf in
            env.withUnsafeMutableBufferPointer { envBuf in
                termos_pty_spawn_env(
                    argvBuf.baseAddress!, envBuf.baseAddress!, &master, Int32(rows),
                    Int32(cols), supervision?.lease.descriptor ?? -1, directory)
            }
        }
        for pointer in args { free(pointer) }
        for pointer in env { free(pointer) }
        guard child > 0, master >= 0 else {
            throw SSHError.unknown(text: "shell: forkpty failed")
        }
        self.fd = master
        let status = ChildStatus(child)
        self.child = status
        exitTask = Task { await status.join() }
    }

    deinit {
        release()
        Task.detached { [child] in _ = await child.terminate() }
    }

    private func release() {
        if !closed {
            closed = true
            readWaiter?.finish(.success(()))
            Darwin.close(fd)
        }
    }

    public func read() async throws -> Data? {
        let claimed: Bool = lock.withLock {
            guard !inFlightRead else { return false }
            inFlightRead = true
            return true
        }
        guard claimed else {
            throw SSHError.unknown(text: "shell: concurrent read")
        }
        defer { lock.withLock { inFlightRead = false } }
        var buffer = [UInt8](repeating: 0, count: 32768)
        while true {
            try Task.checkCancellation()
            let count = try lock.withLock {
                if closed { return 0 }
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n == 0 { release() }
                if n < 0 && errno != EAGAIN && errno != EINTR {
                    release()
                    throw SSHError.unknown(text: "Shell read failed")
                }
                return n
            }
            if count == 0 { return nil }
            if count > 0 { return Data(buffer.prefix(count)) }
            try await waitForReadiness()
        }
    }

    private func waitForReadiness() async throws {
        let waiter = PTYReadWaiter()
        defer { lock.withLock { readWaiter = nil } }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    guard !closed else {
                        continuation.resume()
                        return
                    }
                    readWaiter = waiter
                    waiter.start(fd: fd, continuation: continuation)
                }
            }
        } onCancel: {
            waiter.finish(.failure(CancellationError()))
        }
    }

    public func write(_ data: Data) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        var offset = 0
        while offset < data.count {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw SSHError.unknown(text: "Shell write timed out")
            }
            let count = try lock.withLock {
                guard !closed else { throw SSHError.unknown(text: "Shell closed") }
                let n = data.withUnsafeBytes {
                    Darwin.write(fd, $0.baseAddress! + offset, min(32768, data.count - offset))
                }
                if n < 0 && errno != EAGAIN && errno != EINTR {
                    throw SSHError.unknown(text: "Shell write failed")
                }
                return n
            }
            if count > 0 { offset += count } else { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    public func resize(cols: Int, rows: Int) async throws {
        guard (1...65535).contains(cols), (1...65535).contains(rows) else {
            throw SSHError.unknown(text: "invalid terminal size \(cols)x\(rows)")
        }
        try lock.withLock {
            guard !closed, termos_pty_setwinsz(fd, Int32(rows), Int32(cols)) == 0 else {
                throw SSHError.unknown(text: "Shell resize failed")
            }
        }
    }

    public func close() async {
        lock.withLock { release() }
        _ = await child.terminate()
    }

    public func waitForExit() async -> Int32 { await exitTask.value }
}

private final class PTYReadWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, any Error>?
    private var continuation: CheckedContinuation<Void, any Error>?
    private var source: (any DispatchSourceRead)?

    func start(fd: Int32, continuation: CheckedContinuation<Void, any Error>) {
        lock.withLock {
            if let result {
                continuation.resume(with: result)
                return
            }
            // The source owns its descriptor until the kernel removes the event registration.
            let watched = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard watched >= 0 else {
                continuation.resume(throwing: SSHError.unknown(text: "Cannot watch shell output"))
                return
            }
            let source = DispatchSource.makeReadSource(fileDescriptor: watched, queue: .global())
            source.setCancelHandler { Darwin.close(watched) }
            source.setEventHandler { [weak self] in self?.finish(.success(())) }
            self.continuation = continuation
            self.source = source
            source.resume()
        }
    }

    func finish(_ result: Result<Void, any Error>) {
        lock.withLock {
            guard self.result == nil else { return }
            self.result = result
            source?.cancel()
            source = nil
            continuation?.resume(with: result)
            continuation = nil
        }
    }
}

extension OpenSSHConnection {
    public func openShell(term: String, cols: Int, rows: Int) async throws -> any SSHShell {
        try Task.checkCancellation()
        guard !term.utf8.contains(0), !term.contains(where: { $0.isNewline }) else {
            throw SSHError.unknown(text: "Invalid terminal type")
        }
        return try await admitted { [self] in
            guard await masterResponds() else {
                try Task.checkCancellation()
                noteDeadMaster()
                throw SSHError.connectionLost
            }
            return try lock.withLock {
                try Task.checkCancellation()
                guard alive && !finished && !closing, let lease else { throw SSHError.connectionLost }
                var environment = baseEnvironment
                environment["TERM"] = term
                let shell = try OpenSSHShell(
                    argv: SSHCommandBuilder.shellArguments(
                        sshPath: configuration.sshPath, configFile: SSHConnectionPaths.slaveConfigName,
                        controlSocket: SSHConnectionPaths.controlSocketName, alias: "target"),
                    environment: environment,
                    cols: cols,
                    rows: rows,
                    supervision: ChildSupervision(helper: configuration.askpassPath, lease: lease))
                shells.removeAll { $0.value == nil }
                shells.append(ShellReference(shell))
                return shell
            }
        }
    }
}

final class ShellReference: Sendable {
    nonisolated(unsafe) weak var value: OpenSSHShell?
    init(_ shell: OpenSSHShell) { value = shell }
}
