@testable import TermosSSH
import Foundation
import Testing

@Suite("Exec streams", .serialized)
struct ExecStreamTests {
    private func connect(
        _ context: ConnectionTestContext, outputLimit: Int = 64 * 1024 * 1024, slots: Int = 8
    ) async throws -> any SSHConnection {
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: context.stateDirectory,
                askpassPath: context.askpass,
                execOutputLimit: outputLimit,
                maxConcurrentExecs: slots))
        return try await transport.connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
    }

    private static func drain(_ read: @escaping @Sendable () async throws -> Data?) -> Task<Data, Error> {
        Task {
            var all = Data()
            while let chunk = try await read() {
                #expect(chunk.count <= OpenSSHExecStream.chunkSize)
                all.append(chunk)
            }
            return all
        }
    }

    private static func count(_ read: @escaping @Sendable () async throws -> Data?) -> Task<Int, Error> {
        Task {
            var total = 0
            while let chunk = try await read() {
                #expect(chunk.count <= OpenSSHExecStream.chunkSize)
                total += chunk.count
            }
            return total
        }
    }

    @Test("Output far past the exec limit streams through")
    func largeOutput() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await connect(context, outputLimit: 4096)
        let size = 50 * 1024 * 1024
        let stream = try await connection.execStream("head -c \(size) /dev/zero; printf done >&2; exit 3")
        let stdout = Self.count { try await stream.readStdout() }
        let stderr = Self.drain { try await stream.readStderr() }
        #expect(try await stdout.value == size)
        #expect(try await stderr.value == Data("done".utf8))
        #expect(try await stream.exitStatus() == 3)
        #expect(try await stream.readStdout() == nil)
        await connection.close()
    }

    @Test("Input round-trips and concurrent writes never interleave")
    func inputRoundTrip() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await connect(context)
        let stream = try await connection.execStream("cat")
        let stdout = Self.drain { try await stream.readStdout() }
        let size = 2 * 1024 * 1024
        let first = Data(repeating: UInt8(ascii: "a"), count: size)
        let second = Data(repeating: UInt8(ascii: "b"), count: size)
        async let one: Void = stream.write(first)
        async let two: Void = stream.write(second)
        _ = try await (one, two)
        await stream.closeInput()
        let output = try await stdout.value
        #expect(output == first + second || output == second + first)
        #expect(try await stream.exitStatus() == 0)
        await #expect(throws: SSHError.unknown(text: "Exec input closed")) {
            try await stream.write(Data("late".utf8))
        }
        await connection.close()
    }

    @Test("Closing input fails a blocked write")
    func closeInputDuringWrite() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await connect(context)
        // The loop ends with the server session, so nothing outlives the test.
        let stream = try await connection.execStream(
            "parent=$PPID; while kill -0 $parent 2>/dev/null; do sleep 0.2; done")
        let native = try #require(stream as? OpenSSHExecStream)
        let writer = Task { try await stream.write(Data(count: 16 * 1024 * 1024)) }
        let deadline = ContinuousClock.now + .seconds(5)
        var observedWait = native.hasPendingWrite
        while !observedWait, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            observedWait = native.hasPendingWrite
        }
        try #require(observedWait)
        await stream.closeInput()
        await #expect(throws: SSHError.unknown(text: "Exec input closed")) { try await writer.value }
        await stream.cancel()
        await connection.close()
    }

    @Test("A drained stream releases all pipe descriptors")
    func drainedDescriptors() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await connect(context)
        let stream = try #require(try await connection.execStream("printf done") as? OpenSSHExecStream)
        #expect(try await stream.exitStatus() == 0)
        #expect(try await stream.readStdout() == Data("done".utf8))
        #expect(try await stream.readStdout() == nil)
        #expect(try await stream.readStderr() == nil)
        let stdout = try #require(stream.process.output)
        let stderr = try #require(stream.process.errors)
        #expect(throws: (any Error).self) { try stdout.read(upToCount: 1) }
        #expect(throws: (any Error).self) { try stderr.read(upToCount: 1) }
        await connection.close()
    }

    @Test("Cancel ends the command, fails pending calls and frees its slot")
    func cancelStream() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await connect(context, slots: 1)
        let marker = context.stateDirectory + "/started"
        let stream = try await connection.execStream(
            "touch " + SSHRemoteCommand.quote(marker)
                + "; parent=$PPID; while kill -0 $parent 2>/dev/null; do sleep 0.2; done")
        let end = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: marker))
        let reader = Task { try await stream.readStdout() }
        let status = Task { try await stream.exitStatus() }
        let native = try #require(stream as? OpenSSHExecStream)
        try await waitForPendingReadAndStatus(native)
        let start = ContinuousClock.now
        await stream.cancel()
        await #expect(throws: SSHError.cancelled) { try await reader.value }
        await #expect(throws: SSHError.cancelled) { try await status.value }
        await #expect(throws: SSHError.cancelled) { try await stream.readStderr() }
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(!native.process.isRunning)
        let stdout = try #require(native.process.output)
        let stderr = try #require(native.process.errors)
        #expect(throws: (any Error).self) { try stdout.read(upToCount: 1) }
        #expect(throws: (any Error).self) { try stderr.read(upToCount: 1) }
        await #expect(throws: SSHError.cancelled) { try await stream.write(Data()) }
        let next = try await connection.exec("echo next", stdin: nil, timeout: 10)
        #expect(next.stdoutText == "next\n")
        await connection.close()
    }

    @Test("Cancelling a wait leaves the command running")
    func cancelledWaitKeepsCommand() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await connect(context)
        let stream = try await connection.execStream("read line; echo got $line")
        let status = Task { try await stream.exitStatus() }
        let reader = Task { try await stream.readStdout() }
        let native = try #require(stream as? OpenSSHExecStream)
        try await waitForPendingReadAndStatus(native)
        status.cancel()
        reader.cancel()
        await #expect(throws: SSHError.cancelled) { try await status.value }
        await #expect(throws: SSHError.cancelled) { try await reader.value }
        try await stream.write(Data("x\n".utf8))
        let output = try await Self.drain { try await stream.readStdout() }.value
        #expect(output == Data("got x\n".utf8))
        #expect(try await stream.exitStatus() == 0)
        await connection.close()
    }

    @Test("Closing the connection ends running streams")
    func closeEndsStreams() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await connect(context)
        let stream = try await connection.execStream(
            "printf ready; parent=$PPID; while kill -0 $parent 2>/dev/null; do sleep 0.2; done")
        let ready = try #require(await SessionTests.within(5) { try await stream.readStdout() })
        try #require(try ready.get() == Data("ready".utf8))
        let start = ContinuousClock.now
        await connection.close()
        #expect(ContinuousClock.now - start < .seconds(5))
        await #expect(throws: SSHError.cancelled) { try await stream.exitStatus() }
        let native = try #require(stream as? OpenSSHExecStream)
        #expect(!native.process.isRunning)
        await #expect(throws: SSHError.connectionLost) { try await connection.execStream("true") }
    }

    @Test("A remote exit 255 is reported and master death is loss")
    func statusRules() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await connect(context)
        let remote = try await connection.execStream("sh -c 'exit 255'")
        #expect(try await remote.exitStatus() == 255)
        let marker = context.stateDirectory + "/held"
        let stream = try await connection.execStream(
            "touch " + SSHRemoteCommand.quote(marker)
                + "; parent=$PPID; while kill -0 $parent 2>/dev/null; do sleep 0.2; done")
        let end = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: marker))
        let native = try #require(connection as? OpenSSHConnection)
        let pid = try #require(native.master?.pid)
        Darwin.kill(pid, SIGKILL)
        await #expect(throws: SSHError.connectionLost) { try await stream.exitStatus() }
        await connection.close()
    }

    private func waitForPendingReadAndStatus(_ stream: OpenSSHExecStream) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while !stream.hasPendingReadAndStatus, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(stream.hasPendingReadAndStatus)
    }

    @Test("NUL in a streamed command is rejected")
    func rejectsNUL() async throws {
        let context = try makeContext()
        defer { context.cleanup() }
        let connection = try await connect(context)
        await #expect(throws: SSHError.unknown(text: "Invalid command")) {
            try await connection.execStream("echo a\u{0}b")
        }
        await connection.close()
    }
}
