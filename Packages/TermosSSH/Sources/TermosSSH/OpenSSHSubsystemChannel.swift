import Foundation

/// Keeps the last `limit` bytes appended to it.
final class DiagnosticTail: @unchecked Sendable {
    let limit: Int
    private let lock = NSLock()
    private var bytes = Data()

    init(limit: Int) {
        self.limit = max(0, limit)
    }

    func append(_ chunk: Data) {
        lock.withLock {
            bytes.append(chunk.suffix(limit))
            if bytes.count > limit { bytes = Data(bytes.suffix(limit)) }
        }
    }

    var value: Data { lock.withLock { Data(bytes) } }
}

final class OpenSSHSubsystemChannel: SSHSubsystemChannel {
    static let diagnosticLimit = 8192

    private let stream: OpenSSHExecStream
    private let tail = DiagnosticTail(limit: OpenSSHSubsystemChannel.diagnosticLimit)
    private let drain: Task<Void, Never>

    var isReading: Bool { stream.isReadingStdout }

    init(stream: OpenSSHExecStream) {
        self.stream = stream
        drain = Task.detached { [tail] in
            do {
                while let chunk = try await stream.readStderr() { tail.append(chunk) }
            } catch {}
        }
    }

    deinit {
        drain.cancel()
        Task.detached { [stream] in await stream.cancel() }
    }

    func read() async throws -> Data? {
        if let chunk = try await stream.readStdout() { return chunk }
        let status = try await stream.exitStatus()
        // The process has exited, so stderr reaches EOF and the tail is complete.
        await drain.value
        guard status == 0 else { throw SSHError.sessionFailed }
        return nil
    }

    func write(_ data: Data) async throws {
        do {
            try await stream.write(data)
        } catch let failure as SSHError {
            if !stream.process.isRunning, !Task.isCancelled {
                guard try await stream.exitStatus() == 0 else { throw SSHError.sessionFailed }
            }
            throw failure
        }
    }

    func diagnostics() async -> Data { tail.value }

    func close() async {
        await stream.cancel()
        await drain.value
    }
}

extension OpenSSHConnection {
    public func openSubsystem(_ name: String) async throws -> any SSHSubsystemChannel {
        guard !name.isEmpty, name.utf8.count <= 255,
            name.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw SSHError.unknown(text: "Invalid subsystem name") }

        let argv = SSHCommandBuilder.subsystemArguments(
            sshPath: configuration.sshPath, configFile: SSHConnectionPaths.slaveConfigName,
            controlSocket: SSHConnectionPaths.controlSocketName, alias: "target", name: name)
        return OpenSSHSubsystemChannel(stream: try await openStream(arguments: argv))
    }
}
