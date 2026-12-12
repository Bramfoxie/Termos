import Foundation
import TermosPTY

public final class OpenSSHShell: SSHShell, @unchecked Sendable {
    public let output: AsyncStream<Data>
    private let outputContinuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var fd: Int32
    private let pid: Int32
    private var closed = false
    private var exitTask: Task<Int32, Never>?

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
        let (stream, continuation) = AsyncStream.makeStream(
            of: Data.self, bufferingPolicy: .unbounded)
        self.output = stream
        self.outputContinuation = continuation
        startReader()
    }

    public func write(_ data: Data) async {
        let fd = lock.withLock { closed ? -1 : self.fd }
        guard fd >= 0, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            var off = 0
            while off < data.count {
                let count = termos_pty_write_all(
                    fd, raw.baseAddress! + off, data.count - off)
                if count <= 0 { return }
                off += count
            }
        }
    }

    public func resize(cols: Int, rows: Int) async {
        let fd = lock.withLock { closed ? -1 : self.fd }
        guard fd >= 0 else { return }
        _ = termos_pty_setwinsz(fd, Int32(rows), Int32(cols))
    }

    public func close() async {
        let fd = lock.withLock { () -> Int32 in
            if closed { return -1 }
            closed = true
            return self.fd
        }
        guard fd >= 0 else { return }
        Darwin.close(fd)
        _ = await waitForExit()
    }

    public func waitForExit() async -> Int32 {
        let childPid = pid
        let task = lock.withLock { () -> Task<Int32, Never> in
            if let exitTask { return exitTask }
            let continuation = self.outputContinuation
            let task = Task.detached {
                var status: Int32 = 0
                _ = termos_pty_waitpid(childPid, &status, Int32.max / 1000)
                let code: Int32
                if status & 0x7F == 0 {
                    code = (status >> 8) & 0xFF
                } else {
                    code = 128 + (status & 0x7F)
                }
                continuation.finish()
                return code
            }
            self.exitTask = task
            return task
        }
        let winner = await withTaskGroup(of: Int32?.self, returning: Int32?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(for: .seconds(30))
                return nil
            }
            for await result in group {
                group.cancelAll()
                return result
            }
            return nil
        }
        if let code = winner {
            return code
        }
        Darwin.kill(childPid, SIGKILL)
        return await task.value
    }

    private func startReader() {
        let fd = self.fd
        let continuation = outputContinuation
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 32768)
            while true {
                let count = buffer.withUnsafeMutableBytes {
                    termos_pty_read(fd, $0.baseAddress!, 32768, 200)
                }
                if count > 0 {
                    continuation.yield(Data(buffer[..<Int(count)]))
                } else if count == 0 {
                    continue
                } else {
                    break
                }
            }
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
        lock.withLock { alive && !finished }
    }
}
