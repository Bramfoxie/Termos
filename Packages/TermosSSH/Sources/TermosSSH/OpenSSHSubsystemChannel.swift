import Foundation

final class OpenSSHSubsystemChannel: SSHSubsystemChannel {
    private let stream: OpenSSHExecStream
    private let diagnostics: Task<Data, Never>

    var isReading: Bool { stream.isReadingStdout }

    init(stream: OpenSSHExecStream) {
        self.stream = stream
        diagnostics = Task.detached {
            let limit = 8192
            var tail = Data()
            do {
                while let chunk = try await stream.readStderr() {
                    tail.append(chunk.suffix(limit))
                    if tail.count > limit { tail.removeFirst(tail.count - limit) }
                }
            } catch {}
            return tail
        }
    }

    deinit {
        diagnostics.cancel()
        Task.detached { [stream] in await stream.cancel() }
    }

    func read() async throws -> Data? {
        if let chunk = try await stream.readStdout() { return chunk }
        guard try await stream.exitStatus() == 0 else { throw SSHError.sessionFailed }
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

    func close() async {
        await stream.cancel()
        _ = await diagnostics.value
    }
}

extension OpenSSHConnection {
    public func openSubsystem(_ name: String) async throws -> any SSHSubsystemChannel {
        guard !name.isEmpty, name.utf8.count <= 255,
            name.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw SSHError.sessionFailed }

        let argv = SSHCommandBuilder.subsystemArguments(
            sshPath: configuration.sshPath, configFile: SSHConnectionPaths.slaveConfigName,
            controlSocket: SSHConnectionPaths.controlSocketName, alias: "target", name: name)
        return OpenSSHSubsystemChannel(stream: try await openStream(arguments: argv))
    }
}
