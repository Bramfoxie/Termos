@testable import TermosSSH
import Foundation
import Testing

@Suite("SSH subsystem channels")
struct SubsystemTests {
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
            await #expect(throws: SSHError.sessionFailed) { try await refused.read() }
            await refused.close()
            try await interruptedRead(connection, loseMaster: false)
            try await interruptedRead(connection, loseMaster: true)
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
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
            await #expect(throws: SSHError.connectionLost) { try await reader.value }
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
