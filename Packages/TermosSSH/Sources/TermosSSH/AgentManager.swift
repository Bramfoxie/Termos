import Foundation

final class AgentManager: @unchecked Sendable {
    let socketPath: String
    private let agentPath: String
    private let addPath: String
    private let lock = NSLock()
    private var agent: SpawnedProcess?

    var pidFile: String {
        socketPath + ".pid"
    }

    init(socketPath: String, agentPath: String, addPath: String) {
        self.socketPath = socketPath
        self.agentPath = agentPath
        self.addPath = addPath
    }

    var isRunning: Bool {
        lock.withLock { agent?.isRunning ?? false }
    }

    func start(environment: [String: String]) async throws {
        stop()
        try? FileManager.default.removeItem(atPath: socketPath)
        let proc = try SpawnedProcess(
            path: agentPath,
            arguments: ["-D", "-a", socketPath],
            environment: environment,
            pipeStdout: false,
            pipeStderr: true,
            pipeStdin: false)
        let tag = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
            .deletingLastPathComponent().lastPathComponent
        SSHDebugLog.log("agent-spawned pid=\(proc.pid)", tag: tag)
        lock.withLock { agent = proc }
        try? String(proc.pid).write(toFile: pidFile, atomically: true, encoding: .utf8)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: socketPath) { return }
            if !proc.isRunning {
                lock.withLock { agent = nil }
                throw SSHError.unknown(
                    text: "ssh-agent failed: \(proc.stderrText)")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        stop()
        throw SSHError.unknown(text: "ssh-agent socket did not appear")
    }

    func addKey(pem: Data, environment: [String: String]) async throws {
        var env = environment
        env["SSH_AUTH_SOCK"] = socketPath
        let result = try await ProcessRunner.run(
            path: addPath,
            arguments: ["-q", "-"],
            environment: env,
            stdin: pem,
            timeout: 30)
        guard result.exitCode == 0 else {
            let detail = String(data: result.stderr, encoding: .utf8) ?? ""
            throw SSHError.unknown(text: "ssh-add failed: \(detail)")
        }
    }

    func stop() {
        let proc = lock.withLock { agent }
        lock.withLock { agent = nil }
        try? FileManager.default.removeItem(atPath: pidFile)
        proc?.terminate()
        let deadline = Date().addingTimeInterval(2)
        while let proc, proc.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        proc?.kill()
        try? FileManager.default.removeItem(atPath: socketPath)
    }
}
