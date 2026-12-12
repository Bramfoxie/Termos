import Foundation

struct CompletedProcess: Sendable {
    var exitCode: Int32
    var stdout: Data
    var stderr: Data
}

private final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var eof = false
    private var exceeded = false
    private let handle: FileHandle
    private let limit: Int?

    /// Retains the read handle so the pipe cannot be closed and reused
    /// out from under the drain thread. When `limit` is set, stops
    /// retaining past it and reports `overLimit` instead of growing
    /// without bound.
    init(handle: FileHandle, limit: Int?) {
        self.handle = handle
        self.limit = limit
        let thread = Thread {
            var chunk = [UInt8](repeating: 0, count: 32768)
            while true {
                let count = chunk.withUnsafeMutableBytes {
                    Darwin.read(handle.fileDescriptor, $0.baseAddress!, 32768)
                }
                if count < 0, errno == EINTR { continue }
                if count <= 0 { break }
                let hitLimit = self.lock.withLock { () -> Bool in
                    if let limit, self.data.count + count > limit {
                        self.exceeded = true
                        return true
                    }
                    self.data.append(contentsOf: chunk[..<count])
                    return false
                }
                if hitLimit { break }
            }
            self.lock.withLock { self.eof = true }
        }
        thread.name = "termos-pipe-drain"
        thread.start()
    }

    var snapshot: Data {
        lock.withLock { data }
    }

    var overLimit: Bool {
        lock.withLock { exceeded }
    }

    func waitForEOF(timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while !lock.withLock({ eof }), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
}

final class SpawnedProcess: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var outDrain: PipeDrain?
    private var errDrain: PipeDrain?
    private var stdinPipe: Pipe?
    private var outPipe: Pipe?
    private var errPipe: Pipe?

    var pid: Int32 {
        process.processIdentifier
    }

    var isRunning: Bool {
        process.isRunning
    }

    init(
        path: String,
        arguments: [String],
        environment: [String: String]?,
        pipeStdout: Bool,
        pipeStderr: Bool,
        pipeStdin: Bool,
        outputLimit: Int? = nil
    ) throws {
        // Arguments use the exec convention: arguments[0] names the program
        // and is dropped because Process derives argv[0] from the executable.
        let args = arguments.first == path ? Array(arguments.dropFirst()) : arguments
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        if let environment {
            proc.environment = environment
        }
        if pipeStdout {
            let pipe = Pipe()
            Self.cloexec(pipe)
            proc.standardOutput = pipe
            self.outPipe = pipe
        } else {
            proc.standardOutput = FileHandle.nullDevice
        }
        if pipeStderr {
            let pipe = Pipe()
            Self.cloexec(pipe)
            proc.standardError = pipe
            self.errPipe = pipe
        } else {
            proc.standardError = FileHandle.nullDevice
        }
        if pipeStdin {
            let pipe = Pipe()
            Self.cloexec(pipe)
            proc.standardInput = pipe
            self.stdinPipe = pipe
        } else {
            proc.standardInput = FileHandle.nullDevice
        }
        do {
            try proc.run()
        } catch {
            throw SSHError.unknown(text: "spawn \(path) failed: \(error)")
        }
        if let pipe = self.outPipe {
            outDrain = PipeDrain(handle: pipe.fileHandleForReading, limit: outputLimit)
            try? pipe.fileHandleForWriting.close()
        }
        if let pipe = self.errPipe {
            errDrain = PipeDrain(handle: pipe.fileHandleForReading, limit: outputLimit)
            try? pipe.fileHandleForWriting.close()
        }
        if let pipe = self.stdinPipe {
            try? pipe.fileHandleForReading.close()
        }
        process = proc
    }

    /// Spawned helpers must not inherit our pipe ends: a leaked write end
    /// held by a grandchild would delay EOF forever.
    private static func cloexec(_ pipe: Pipe) {
        for fd in [pipe.fileHandleForReading.fileDescriptor, pipe.fileHandleForWriting.fileDescriptor] {
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
            }
        }
    }

    /// Writes stdin within `deadline`; a blocked pipe fails instead of
    /// stalling the timeout clock, and I/O errors propagate to the caller.
    func writeStdin(_ data: Data, deadline: Date) throws {
        guard let pipe = lock.withLock({ stdinPipe }) else { return }
        let handle = pipe.fileHandleForWriting
        let fd = handle.fileDescriptor
        var off = 0
        let bytes = [UInt8](data)
        while off < bytes.count {
            if Date() > deadline {
                throw SSHError.unknown(text: "stdin write timed out")
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, 100)
            if ready < 0 {
                if errno == EINTR { continue }
                throw SSHError.unknown(text: "stdin poll failed")
            }
            if ready == 0 { continue }
            if pfd.revents & Int16(POLLERR | POLLNVAL) != 0 {
                throw SSHError.unknown(text: "stdin pipe broken")
            }
            let count = bytes.withUnsafeBytes {
                Darwin.write(fd, $0.baseAddress! + off, bytes.count - off)
            }
            if count > 0 {
                off += count
                continue
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw SSHError.unknown(text: "stdin write failed")
            }
        }
    }

    func closeStdin() {
        guard let pipe = lock.withLock({ stdinPipe }) else { return }
        lock.withLock { stdinPipe = nil }
        try? pipe.fileHandleForWriting.close()
    }

    @discardableResult
    func waitForExit(timeout: TimeInterval = 5) -> Int32 {
        let deadline = Date().addingTimeInterval(timeout)
        while isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        return process.terminationStatus
    }

    func terminate() {
        if process.isRunning {
            process.terminate()
        }
    }

    func kill() {
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
    }

    var stdoutData: Data {
        if !process.isRunning {
            outDrain?.waitForEOF()
        }
        return outDrain?.snapshot ?? Data()
    }

    var stderrData: Data {
        if !process.isRunning {
            errDrain?.waitForEOF()
        }
        return errDrain?.snapshot ?? Data()
    }

    var overOutputLimit: Bool {
        (outDrain?.overLimit ?? false) || (errDrain?.overLimit ?? false)
    }

    var stderrText: String {
        String(data: stderrData, encoding: .utf8) ?? ""
    }
}

private final class CancelledFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.withLock { flag = true }
    }

    var isSet: Bool {
        lock.withLock { flag }
    }
}
private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: SpawnedProcess?

    func store(_ process: SpawnedProcess) {
        lock.withLock { self.process = process }
    }

    func kill() {
        lock.withLock { process }?.kill()
    }
}

enum ProcessRunner {
    static func run(
        path: String,
        arguments: [String],
        environment: [String: String]? = nil,
        stdin: Data? = nil,
        timeout: TimeInterval? = 30,
        stdinTimeout: TimeInterval = 30,
        outputLimit: Int? = nil
    ) async throws -> CompletedProcess {
        let box = ProcessBox()
        let cancelled = CancelledFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    let result: Result<CompletedProcess, Error>
                    do {
                        let proc = try SpawnedProcess(
                            path: path,
                            arguments: arguments,
                            environment: environment,
                            pipeStdout: true,
                            pipeStderr: true,
                            pipeStdin: stdin != nil,
                            outputLimit: outputLimit)
                        box.store(proc)
                        if cancelled.isSet {
                            proc.kill()
                            _ = proc.waitForExit()
                            result = .failure(SSHError.cancelled)
                        } else {
                            if let stdin {
                                do {
                                    try proc.writeStdin(
                                        stdin,
                                        deadline: Date().addingTimeInterval(stdinTimeout))
                                } catch {
                                    proc.kill()
                                    _ = proc.waitForExit()
                                    if cancelled.isSet {
                                        result = .failure(SSHError.cancelled)
                                    } else {
                                        result = .failure(error)
                                    }
                                    continuation.resume(with: result)
                                    return
                                }
                            }
                            proc.closeStdin()
                            let deadline = timeout.map { Date().addingTimeInterval($0) }
                            while proc.isRunning, !proc.overOutputLimit,
                                deadline.map({ Date() < $0 }) ?? true
                            {
                                if cancelled.isSet { break }
                                Thread.sleep(forTimeInterval: 0.05)
                            }
                            if cancelled.isSet {
                                proc.kill()
                                _ = proc.waitForExit()
                                result = .failure(SSHError.cancelled)
                            } else if proc.overOutputLimit {
                                proc.kill()
                                _ = proc.waitForExit()
                                result = .failure(
                                    SSHError.unknown(
                                        text: "\(path) exceeded output limit"))
                            } else if proc.isRunning {
                                proc.kill()
                                _ = proc.waitForExit()
                                result = .failure(SSHError.unknown(text: "\(path) timed out"))
                            } else {
                                let code = proc.waitForExit()
                                result = .success(
                                    CompletedProcess(
                                        exitCode: code,
                                        stdout: proc.stdoutData,
                                        stderr: proc.stderrData))
                            }
                        }
                    } catch {
                        if cancelled.isSet, !(error is CancellationError) {
                            result = .failure(SSHError.cancelled)
                        } else {
                            result = .failure(error)
                        }
                    }
                    continuation.resume(with: result)
                }
            } as CompletedProcess
        } onCancel: {
            cancelled.set()
            box.kill()
        }
    }
}
