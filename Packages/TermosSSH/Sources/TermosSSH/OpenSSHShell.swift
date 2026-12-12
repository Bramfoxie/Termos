import Foundation
import TermosPTY

public final class OpenSSHShell: SSHShell, @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private let pid: Int32
    private var closed = false
    private var epoch = 0
    private var eofReached = false
    private var inFlightRead = false
    private let exitTask: Task<Int32, Never>

    init(argv: [String], environment: [String: String], cols: Int, rows: Int) throws {
        var args: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        args.append(nil)
        var env: [UnsafeMutablePointer<CChar>?] = environment.map { key, value in
            strdup("\(key)=\(value)")
        }
        env.append(nil)
        var master: Int32 = -1
        let child = args.withUnsafeMutableBufferPointer { argvBuf in
            env.withUnsafeMutableBufferPointer { envBuf in
                termos_pty_spawn_env(
                    argvBuf.baseAddress!, envBuf.baseAddress!, &master, Int32(rows),
                    Int32(cols))
            }
        }
        for pointer in args { free(pointer) }
        for pointer in env { free(pointer) }
        guard child > 0, master >= 0 else {
            throw SSHError.unknown(text: "shell: forkpty failed")
        }
        self.fd = master
        self.pid = child
        self.exitTask = Task.detached {
            var status: Int32 = 0
            _ = termos_pty_waitpid(child, &status, Int32.max / 1000)
            if status & 0x7F == 0 {
                return (status >> 8) & 0xFF
            }
            return 128 + (status & 0x7F)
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
        let (fd, epoch): (Int32, Int) = lock.withLock {
            (closed || eofReached) ? (-1, self.epoch) : (self.fd, self.epoch)
        }
        var buffer = [UInt8](repeating: 0, count: 32768)
        while true {
            try Task.checkCancellation()
            let current = lock.withLock { (closed, epoch, eofReached, self.fd) }
            if current.0 || current.1 != epoch || current.2 {
                return nil
            }
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress!, 32768)
            }
            if count > 0 {
                let chunk = Data(buffer[..<count])
                let stillCurrent = lock.withLock { !closed && epoch == self.epoch }
                guard stillCurrent else { return nil }
                return chunk
            }
            if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) {
                lock.withLock { eofReached = true }
                return nil
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        let (fd, epoch): (Int32, Int) = lock.withLock { closed ? (-1, self.epoch) : (self.fd, self.epoch) }
        guard fd >= 0 else {
            throw SSHError.unknown(text: "shell: write on closed shell")
        }
        let deadline = Date().addingTimeInterval(10)
        var off = 0
        let bytes = [UInt8](data)
        while off < bytes.count {
            try Task.checkCancellation()
            let current = lock.withLock { (closed, epoch) }
            if current.0 || current.1 != epoch {
                throw SSHError.unknown(text: "shell: closed during write")
            }
            let count = bytes.withUnsafeBytes {
                Darwin.write(fd, $0.baseAddress! + off, bytes.count - off)
            }
            if count > 0 {
                off += count
                continue
            }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN { }
                else {
                    throw SSHError.unknown(text: "shell: write failed")
                }
            }
            if Date() > deadline {
                throw SSHError.unknown(text: "shell: write timed out")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    public func resize(cols: Int, rows: Int) async throws {
        guard (1...65535).contains(cols), (1...65535).contains(rows) else {
            throw SSHError.unknown(text: "invalid terminal size \(cols)x\(rows)")
        }
        let fd = lock.withLock { closed ? -1 : self.fd }
        guard fd >= 0 else {
            throw SSHError.unknown(text: "shell: resize on closed shell")
        }
        if termos_pty_setwinsz(fd, Int32(rows), Int32(cols)) != 0 {
            throw SSHError.unknown(text: "shell: resize failed")
        }
    }

    public func close() async {
        let fd = lock.withLock { () -> Int32 in
            if closed { return -1 }
            closed = true
            epoch += 1
            return self.fd
        }
        guard fd >= 0 else { return }
        Darwin.close(fd)
        await terminateChild()
    }

    public func waitForExit() async -> Int32 {
        await exitTask.value
    }

    private func terminateChild() async {
        if Darwin.kill(pid, 0) != 0 { return }
        Darwin.kill(pid, SIGTERM)
        // Bounded escalation without a task group: reap ownership stays
        // with exitTask, here we only confirm death before escalating.
        let deadline = Date().addingTimeInterval(2)
        while Darwin.kill(pid, 0) == 0, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if Darwin.kill(pid, 0) == 0 {
            Darwin.kill(pid, SIGKILL)
        }
    }
}

extension OpenSSHConnection {
    public func openShell(term: String, cols: Int, rows: Int) async throws -> any SSHShell {
        guard isUsable() else {
            throw SSHError.connectionLost
        }
        var environment = baseEnvironment
        environment["TERM"] = term
        let shell = try OpenSSHShell(
            argv: SSHCommandBuilder.shellArguments(
                sshPath: configuration.sshPath, configFile: paths.slaveConfigFile,
                controlSocket: paths.controlSocket, alias: "target"),
            environment: environment,
            cols: cols,
            rows: rows)
        trackShell(shell)
        return shell
    }

    func isUsable() -> Bool {
        lock.withLock { alive && !finished && !closing }
    }
}
