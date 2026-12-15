import Foundation
import TermosPTY

public final class OpenSSHShell: SSHShell, @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private let child: ChildStatus
    private var closed = false
    var hasPendingRead: Bool { lock.withLock { inFlightRead } }
    var ownsDescriptor: Bool { lock.withLock { !closed } }
    var queuedWriteCount: Int { writeGate.waitingCount }
    private let endLog: String?
    private var inFlightRead = false
    private var readWaiter: DescriptorWaiter?
    private let writeGate = AsyncGate(capacity: 1, maximumWaiting: 64)

    init(
        argv: [String], environment: [String: String], cols: Int, rows: Int,
        supervision: ChildSupervision? = nil, endLog: String? = nil
    ) throws {
        self.endLog = endLog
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
        supervision?.lease.track(child)
        let status = ChildStatus(child)
        self.child = status
        Task { _ = await status.join() }
    }

    deinit {
        removeEndLog()
        releaseLocked()?.finish(.success(()))
        Task.detached { [child] in _ = await child.terminate() }
    }

    /// Returns the pending read waiter, which the caller finishes after
    /// unlocking: finishing resumes a continuation.
    private func releaseLocked() -> DescriptorWaiter? {
        guard !closed else { return nil }
        closed = true
        Darwin.close(fd)
        return readWaiter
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
            var released: DescriptorWaiter?
            let count = lock.withLock { () -> Int in
                if closed { return 0 }
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) {
                    released = releaseLocked()
                    return n < 0 ? Int.min : 0
                }
                return n
            }
            released?.finish(.success(()))
            if count == Int.min { throw SSHError.unknown(text: "Shell read failed") }
            if count == 0 { return nil }
            if count > 0 { return Data(buffer.prefix(count)) }
            try await waitForReadiness()
        }
    }

    private func waitForReadiness() async throws {
        let waiter = DescriptorWaiter(.read)
        defer { lock.withLock { readWaiter = nil } }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let armed = lock.withLock {
                    guard !closed else { return false }
                    readWaiter = waiter
                    waiter.arm(fd: fd)
                    return true
                }
                if armed { waiter.wait(continuation) } else { continuation.resume() }
            }
        } onCancel: {
            waiter.finish(.failure(CancellationError()))
        }
    }

    public func write(_ data: Data) async throws {
        do {
            try await writeGate.withSlot { try await writeAll(data) }
        } catch AsyncGate.AdmissionError.full {
            throw SSHError.unknown(text: "Write queue full")
        }
    }

    private func writeAll(_ data: Data) async throws {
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
        lock.withLock { releaseLocked() }?.finish(.success(()))
        _ = await child.terminate()
        removeEndLog()
    }

    public func waitForEnd() async -> SSHShellEnd {
        let status = await waitForExit()
        guard status == 255, let endLog else { return ShellEndLog.classify(status: status, log: nil) }
        let text = try? String(contentsOfFile: endLog, encoding: .utf8)
        return ShellEndLog.classify(status: status, log: text)
    }

    private func removeEndLog() {
        if let endLog { try? FileManager.default.removeItem(atPath: endLog) }
    }

    public func waitForExit() async -> Int32 {
        while !Task.isCancelled {
            if let status = child.pollExit() { return status }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
        }
        return -1
    }
}

extension OpenSSHConnection {
    public func openShell(term: String, cols: Int, rows: Int) async throws -> any SSHShell {
        try Task.checkCancellation()
        guard !term.utf8.contains(0), !term.contains(where: { $0.isNewline }) else {
            throw SSHError.unknown(text: "Invalid terminal type")
        }
        return try await admitted { [self] in
            guard !transportLost() else {
                noteDeadMaster()
                throw SSHError.connectionLost
            }
            await beforeShellLaunch?()
            return try lock.withLock {
                try Task.checkCancellation()
                guard alive && !finished && !closing, let lease else { throw SSHError.connectionLost }
                var environment = baseEnvironment
                environment["TERM"] = term
                // The stale sweep removes only log names of this form.
                let logName = "x-\(UUID().uuidString).log"
                let shell = try OpenSSHShell(
                    argv: SSHCommandBuilder.shellArguments(
                        sshPath: configuration.sshPath, configFile: SSHConnectionPaths.slaveConfigName,
                        controlSocket: SSHConnectionPaths.controlSocketName, alias: "target", log: logName),
                    environment: environment,
                    cols: cols,
                    rows: rows,
                    supervision: ChildSupervision(helper: configuration.askpassPath, lease: lease),
                    endLog: lease.directory + "/" + logName)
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
