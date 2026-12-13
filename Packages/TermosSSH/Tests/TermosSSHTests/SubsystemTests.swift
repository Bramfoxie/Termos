@testable import TermosSSH
import Foundation
import Testing

@Suite("SSH subsystem channels")
struct SubsystemTests {
    @Test("A subsystem can end output while it still needs input")
    func outputHalfClose() async throws {
        let process = try SpawnedProcess(
            path: "/bin/sh", arguments: ["-c", "printf x; exec 1>&-; read line"],
            environment: [:], pipeStdout: true, pipeStderr: true, pipeStdin: true, buffered: true)
        let channel = OpenSSHSubsystemChannel(stream: OpenSSHExecStream(
            process: process, classify: { .success($0) }))
        do {
            #expect(try await channel.read() == Data("x".utf8))
            let end = await SessionTests.within(2) { try await channel.read() }
            #expect(end != nil)
            #expect(try end?.get() == nil)
            #expect(process.isRunning)
            try await channel.write(Data("done\n".utf8))
            try await channel.waitForExit()
        } catch {
            await channel.close()
            throw error
        }
        await channel.close()
    }

    @Test("SFTP version exchange, concurrent channels, close and master loss")
    func subsystemChannels() async throws {
        let context = try makeContext(extraOptions: ["MaxSessions 32"])
        defer { context.cleanup() }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: context.stateDirectory, askpassPath: context.askpass,
                maxConcurrentExecs: 20))
        let connection = try await transport.connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [], promptHandler: acceptHostKeys())
        try await Self.exercise(connection)
    }

    static func exercise(_ connection: any SSHConnection) async throws {
        do {
            try await concurrentChannels(connection)
            let refused = try await connection.openSubsystem("nonexistent-subsystem")
            #expect(try await refused.read() == nil)
            await #expect(throws: SSHError.sessionFailed) { try await refused.waitForExit() }
            await refused.close()
            await #expect(throws: SSHError.unknown(text: "Invalid subsystem name")) {
                _ = try await connection.openSubsystem("sftp -x")
            }
            try await interruptedRead(connection, loseMaster: false)
            try await interruptedRead(connection, loseMaster: true)
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    @Test("A refused subsystem session fails its exit wait and keeps the client's stderr")
    func refusedSessionDiagnostics() async throws {
        let context = try makeContext(extraOptions: ["MaxSessions 1"])
        defer { context.cleanup() }
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: context.stateDirectory, askpassPath: context.askpass))
        let connection = try await transport.connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [], promptHandler: acceptHostKeys())
        do {
            let first = try await connection.openSubsystem("sftp")
            try await Self.negotiate(first)
            let second = try await connection.openSubsystem("sftp")
            #expect(try await second.read() == nil)
            await #expect(throws: SSHError.sessionFailed) { try await second.waitForExit() }
            let text = String(decoding: await second.diagnostics(), as: UTF8.self)
            #expect(text.contains("session request failed"))
            await second.close()
            await first.close()
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    @Test("The diagnostic tail keeps only the newest bytes")
    func diagnosticTailIsBounded() {
        let tail = DiagnosticTail(limit: 8)
        tail.append(Data("abc".utf8))
        tail.append(Data("defghij".utf8))
        #expect(tail.value == Data("cdefghij".utf8))
        tail.append(Data(repeating: 0x41, count: 100_000))
        #expect(tail.value == Data(repeating: 0x41, count: 8))
    }

    private static func concurrentChannels(_ connection: any SSHConnection) async throws {
        let channels = try await withThrowingTaskGroup(of: (any SSHSubsystemChannel).self) { group in
            for _ in 0..<20 {
                group.addTask {
                    let channel = try await connection.openSubsystem("sftp")
                    try await negotiate(channel)
                    return channel
                }
            }
            var channels: [any SSHSubsystemChannel] = []
            for try await channel in group { channels.append(channel) }
            return channels
        }
        #expect(channels.count == 20)
        await withTaskGroup(of: Void.self) { group in
            for channel in channels { group.addTask { await channel.close() } }
        }
    }

    private static func interruptedRead(_ connection: any SSHConnection, loseMaster: Bool) async throws {
        let channel = try await connection.openSubsystem("sftp")
        try await negotiate(channel)
        let native = try #require(channel as? OpenSSHSubsystemChannel)
        let owner = try #require(connection as? OpenSSHConnection)
        let pid = try #require(owner.master?.pid)
        let reader = Task { try await channel.read() }
        defer { reader.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !native.isReading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(native.isReading)
        if loseMaster {
            try #require(kill(pid, SIGKILL) == 0)
            do {
                #expect(try await reader.value == nil)
            } catch {
                #expect(error as? SSHError == .connectionLost)
            }
            await #expect(throws: SSHError.connectionLost) { try await channel.waitForExit() }
        } else {
            await channel.close()
            await #expect(throws: SSHError.cancelled) { try await reader.value }
        }
    }

    private static func negotiate(_ channel: any SSHSubsystemChannel) async throws {
        // SFTP v3 SSH_FXP_INIT, with a four-byte packet length.
        try await channel.write(Data([0, 0, 0, 5, 1, 0, 0, 0, 3]))
        var reply = Data()
        while reply.count < 9 {
            reply.append(try #require(try await channel.read()))
        }
        let length = reply.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        try #require((5...65536).contains(length))
        while reply.count < 4 + length {
            reply.append(try #require(try await channel.read()))
        }
        #expect(reply.count == 4 + length)
        #expect(Array(reply[4..<9]) == [2, 0, 0, 0, 3])
    }
}
