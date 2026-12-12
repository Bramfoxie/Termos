import Foundation

/// Runs an executable with piped stdin and stdout as an SFTP channel.
/// Used with /usr/libexec/sftp-server in tests, and later with ssh -s sftp.
public actor ProcessSFTPChannel: SFTPChannel {
    private let process: Process
    private let input: BackgroundFileIO
    private let output: BackgroundFileIO
    private var closed = false

    public init(
        executableURL: URL,
        arguments: [String] = [],
        currentDirectoryURL: URL? = nil
    ) throws {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        self.input = BackgroundFileIO(
            label: "com.termos.sftp.stdin", handle: stdinPipe.fileHandleForWriting
        )
        self.output = BackgroundFileIO(
            label: "com.termos.sftp.stdout", handle: stdoutPipe.fileHandleForReading
        )
    }

    deinit {
        if process.isRunning {
            process.terminate()
        }
    }

    public func read() async throws -> Data? {
        if closed {
            return nil
        }
        do {
            return try await output.read(upToCount: 64 * 1024)
        } catch {
            if closed {
                return nil
            }
            throw error
        }
    }

    public func write(_ data: Data) async throws {
        if closed {
            throw SFTPError.closed
        }
        try await input.write(data)
    }

    public func close() async {
        if closed {
            return
        }
        closed = true
        input.close()
        if process.isRunning {
            process.terminate()
        }
        await waitForExit()
        output.close()
    }

    private func waitForExit() async {
        guard process.isRunning else {
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = ExitGate()
            process.terminationHandler = { _ in
                gate.finish(continuation)
            }
            if !process.isRunning {
                gate.finish(continuation)
            }
        }
    }
}

private final class ExitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func finish(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first {
            continuation.resume()
        }
    }
}
