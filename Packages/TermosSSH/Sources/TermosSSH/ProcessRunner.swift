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

    init(fd: Int32) {
        let pipeFD = fd
        let thread = Thread {
            var chunk = [UInt8](repeating: 0, count: 32768)
            while true {
                let count = chunk.withUnsafeMutableBytes {
                    Darwin.read(pipeFD, $0.baseAddress!, 32768)
                }
                if count <= 0 { break }
                self.lock.withLock {
                    self.data.append(contentsOf: chunk[..<count])
                }
            }
            self.lock.withLock { self.eof = true }
        }
        thread.name = "termos-pipe-drain"
        thread.start()
    }

    var snapshot: Data {
        lock.withLock { data }
    }

    func waitForEOF(timeout: TimeInterval = 2) {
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
        pipeStdin: Bool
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
            proc.standardOutput = pipe
            self.outPipe = pipe
        } else {
            proc.standardOutput = FileHandle.nullDevice
        }
        if pipeStderr {
            let pipe = Pipe()
            proc.standardError = pipe
            self.errPipe = pipe
        } else {
            proc.standardError = FileHandle.nullDevice
        }
        if pipeStdin {
            let pipe = Pipe()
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
            outDrain = PipeDrain(fd: pipe.fileHandleForReading.fileDescriptor)
            try? pipe.fileHandleForWriting.close()
        }
        if let pipe = self.errPipe {
            errDrain = PipeDrain(fd: pipe.fileHandleForReading.fileDescriptor)
            try? pipe.fileHandleForWriting.close()
        }
        if let pipe = self.stdinPipe {
            try? pipe.fileHandleForReading.close()
        }
        process = proc
    }

    func writeStdin(_ data: Data) {
        guard let pipe = lock.withLock({ stdinPipe }) else { return }
        let handle = pipe.fileHandleForWriting
        data.withUnsafeBytes { raw in
            var off = 0
            while off < data.count {
                do {
                    try handle.write(contentsOf: raw[off...])
                    off = data.count
                } catch {
                    return
                }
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

    var stderrText: String {
        String(data: stderrData, encoding: .utf8) ?? ""
    }
}

private final class CancelFlag: @unchecked Sendable {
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
        timeout: TimeInterval? = 30
    ) async throws -> CompletedProcess {
        let box = ProcessBox()
        let cancelled = CancelFlag()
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
                            pipeStdin: stdin != nil)
                        box.store(proc)
                        if cancelled.isSet {
                            proc.kill()
                            _ = proc.waitForExit()
                            result = .failure(SSHError.cancelled)
                        } else {
                            if let stdin {
                                proc.writeStdin(stdin)
                            }
                            proc.closeStdin()
                            let deadline = timeout.map { Date().addingTimeInterval($0) }
                            while proc.isRunning, deadline.map({ Date() < $0 }) ?? true {
                                Thread.sleep(forTimeInterval: 0.05)
                            }
                            if proc.isRunning {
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
                        result = .failure(error)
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
