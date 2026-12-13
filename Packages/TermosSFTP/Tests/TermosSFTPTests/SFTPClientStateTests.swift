import Foundation
import Testing

@testable import TermosSFTP

/// Passes everything to a MemoryServer and lets a test hold back a read or
/// the close.
private final class GatedChannel: SFTPChannel, @unchecked Sendable {
    let base: MemoryServer
    private let lock = NSLock()
    private var holdsReads = false
    private var holdsClose = false
    private var readWaiters: [CheckedContinuation<Void, Never>] = []
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var closeStarted = false
    private(set) var closeFinished = false

    init(_ base: MemoryServer) {
        self.base = base
    }

    var parkedReads: Int { lock.withLock { readWaiters.count } }

    func holdReads() { lock.withLock { holdsReads = true } }
    func holdClose() { lock.withLock { holdsClose = true } }

    func releaseReads() {
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            holdsReads = false
            let taken = readWaiters
            readWaiters = []
            return taken
        }
        waiting.forEach { $0.resume() }
    }

    func releaseClose() {
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            holdsClose = false
            let taken = closeWaiters
            closeWaiters = []
            return taken
        }
        waiting.forEach { $0.resume() }
    }

    func read() async throws -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if holdsReads {
                readWaiters.append(continuation)
                lock.unlock()
            } else {
                lock.unlock()
                continuation.resume()
            }
        }
        return try await base.read()
    }

    func write(_ data: Data) async throws {
        try await base.write(data)
    }

    func close() async {
        lock.withLock { closeStarted = true }
        await base.close()
        releaseReads()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if holdsClose {
                closeWaiters.append(continuation)
                lock.unlock()
            } else {
                lock.unlock()
                continuation.resume()
            }
        }
        lock.withLock { closeFinished = true }
    }
}

private let versionPacket = Data([0, 0, 0, 5, 2, 0, 0, 0, 3])

@Suite(.timeLimit(.minutes(1))) struct SFTPClientStateTests {
    @Test func aCloseDuringTheHandshakeEndsStartWithClosed() async throws {
        let server = MemoryServer()
        let channel = GatedChannel(server)
        channel.holdReads()
        let client = SFTPClient(channel: channel)
        let task = Task { try await client.start() }
        while channel.parkedReads == 0 { await Task.yield() }
        await client.close()
        await expectError(.closed) { try await task.value }
        await expectError(.closed) { _ = try await client.stat("/") }
    }

    @Test func startAfterTheConnectionFailedThrowsTheError() async throws {
        try await withMemoryClient { client, server in
            server.disconnect()
            await server.waitUntil { $0.channelClosed }
            await expectError(.connectionLost) { try await client.start() }
        }
    }

    @Test func aCancelledSecondStartLeavesTheFirstRunning() async throws {
        let server = MemoryServer()
        server.configure { $0.answersInit = false }
        let client = SFTPClient(channel: server)
        let first = Task { try await client.start() }
        await server.waitUntil { $0.channelWrites >= 1 }
        let second = Task { try await client.start() }
        second.cancel()
        await expectCancellation { try await second.value }
        server.inject(versionPacket)
        try await first.value
        _ = try await client.stat("/")
        await client.close()
    }

    @Test func tasksSpawnedAfterShutdownAreCancelledAtOnce() async throws {
        let server = MemoryServer()
        let connection = SFTPConnection(channel: server, maximumOutstandingRequests: 4, stallTimeout: nil)
        await connection.fail(.closed)
        connection.startWriter()
        connection.startPump()
        connection.startWatchdog()
        #expect(connection.runningTaskCount == 0)
    }

    @Test func aSecondCloseReturnsOnlyAfterTheChannelIsClosed() async throws {
        let server = MemoryServer()
        let channel = GatedChannel(server)
        let client = SFTPClient(channel: channel)
        try await client.start()
        channel.holdClose()
        let first = Task { await client.close() }
        while !channel.closeStarted { await Task.yield() }
        let second = Task { () -> Bool in
            await client.close()
            return channel.closeFinished
        }
        for _ in 0..<500 { await Task.yield() }
        channel.releaseClose()
        await first.value
        #expect(await second.value)
    }
}
