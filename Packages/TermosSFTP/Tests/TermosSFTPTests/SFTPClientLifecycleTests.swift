import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPClientLifecycleTests {
    @Test func channelWritesNeverOverlap() async throws {
        let server = MemoryServer()
        server.configure { $0.simulateSlowChannelWrite = true }
        try await withMemoryClient(server) { client, server in
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<16 {
                    group.addTask { _ = try await client.stat("/") }
                }
                try await group.waitForAll()
            }
            #expect(server.maxConcurrentChannelWrites == 1)
            #expect(server.channelWrites == 17)
        }
    }

    @Test func channelLossFailsEveryPendingRequest() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/c", Data("x".utf8))
            $0.intercept = { _, _ in .hold }
        }
        try await withTransfer(server) { client, server, dir in
            let first = Task { _ = try await client.stat("/a") }
            let second = Task { _ = try await client.stat("/b") }
            let third = Task {
                _ = try await client.download(remotePath: "/c", to: dir.appendingPathComponent("out.bin"))
            }
            await server.waitUntil { $0.heldCount == 3 }
            server.disconnect()
            await expectError(.connectionLost) { try await first.value }
            await expectError(.connectionLost) { try await second.value }
            await expectError(.connectionLost) { try await third.value }
            await expectError(.connectionLost) { _ = try await client.stat("/d") }
        }
    }

    @Test func cancelledRequestLeavesOthersRunning() async throws {
        let server = MemoryServer()
        server.configure { $0.intercept = { _, _ in .hold } }
        try await withMemoryClient(server) { client, server in
            let first = Task { _ = try await client.stat("/") }
            let second = Task { _ = try await client.stat("/") }
            await server.waitUntil { $0.heldCount == 2 }
            first.cancel()
            await expectCancellation { try await first.value }
            server.configure { $0.intercept = nil }
            #expect(server.releaseHeld() == 2)
            _ = try await second.value
            _ = try await client.stat("/")
        }
    }

    @Test func requestBeforeStartFailsWithNotStarted() async throws {
        let client = SFTPClient(channel: MemoryServer())
        await expectError(.notStarted) { _ = try await client.stat("/") }
        await client.close()
    }

    @Test func failedStartIsStickyAndClosesChannel() async throws {
        let server = MemoryServer()
        server.disconnect()
        let client = SFTPClient(channel: server)
        await expectError(.connectionLost) { try await client.start() }
        await expectError(.connectionLost) { try await client.start() }
        await expectError(.connectionLost) { _ = try await client.stat("/") }
        #expect(server.channelClosed)
        await client.close()
    }

    @Test func concurrentStartsPerformOneHandshake() async throws {
        let server = MemoryServer()
        let client = SFTPClient(channel: server)
        try await withThrowingTaskGroup(of: UInt32.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await client.start()
                    return await client.serverVersion
                }
            }
            for try await version in group {
                #expect(version == 3)
            }
        }
        #expect(server.channelWrites == 1)
        await client.close()
    }

    @Test func cancellingStartEndsIt() async throws {
        let server = MemoryServer()
        server.configure { $0.answersInit = false }
        let client = SFTPClient(channel: server)
        let task = Task { try await client.start() }
        await server.waitUntil { $0.channelWrites >= 1 }
        task.cancel()
        do {
            try await task.value
            Issue.record("Expected cancellation")
        } catch is CancellationError {
        }
        #expect(server.channelClosed)
        await client.close()
    }

    @Test func silentServerFailsHandshakeWithTimeout() async throws {
        let server = MemoryServer()
        server.configure { $0.answersInit = false }
        let client = SFTPClient(
            channel: server,
            configuration: SFTPClientConfiguration(stallTimeout: .milliseconds(100))
        )
        await expectError(.timedOut) { try await client.start() }
        #expect(server.channelClosed)
    }

    @Test func stalledServerFailsPendingRequestsWithTimeout() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, _ in
                request.type == SFTPPacketType.stat.rawValue ? .drop : .handle
            }
        }
        let client = SFTPClient(
            channel: server,
            configuration: SFTPClientConfiguration(stallTimeout: .milliseconds(100))
        )
        try await client.start()
        await expectError(.timedOut) { _ = try await client.stat("/") }
        await expectError(.timedOut) { _ = try await client.stat("/again") }
        await server.waitUntil { $0.channelClosed }
        await client.close()
    }

    @Test func protocolViolationKeepsCauseAndClosesChannel() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, _ in
                request.type == SFTPPacketType.stat.rawValue
                    ? .reply([Data([0xff, 0xff, 0xff, 0xff, 103])]) : .handle
            }
        }
        try await withMemoryClient(server) { client, server in
            await expectError(.packetTooLarge(length: 0xffff_ffff)) { _ = try await client.stat("/") }
            await server.waitUntil { $0.channelClosed }
        }
    }

    @Test func outstandingRequestsAreBounded() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, _ in
                request.type == SFTPPacketType.stat.rawValue ? .hold : .handle
            }
        }
        try await withMemoryClient(
            server, configuration: SFTPClientConfiguration(maximumOutstandingRequests: 2)
        ) { client, server in
            let tasks = (0..<5).map { _ in Task { try await client.stat("/") } }
            var answered = 0
            while answered < 5 {
                await server.waitUntil { $0.heldCount > 0 }
                answered += server.releaseHeld()
            }
            for task in tasks {
                _ = try await task.value
            }
            #expect(server.peakHeld == 2)
        }
    }

    @Test func droppedClientClosesTheChannel() async throws {
        let server = MemoryServer()
        do {
            let client = SFTPClient(channel: server)
            try await client.start()
            _ = try await client.stat("/")
        }
        await server.waitUntil { $0.channelClosed }
    }

    @Test func statusOKForANonStatusRequestIsUnexpected() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, server in
                request.type == SFTPPacketType.realpath.rawValue
                    ? .reply([server.statusPacket(request.id, .ok)]) : .handle
            }
        }
        try await withMemoryClient(server) { client, _ in
            await expectError(.unexpectedResponse) { _ = try await client.realpath("/") }
        }
    }

    @Test func closeHandleRunsInACancelledTask() async throws {
        let server = MemoryServer()
        server.setFile("/f", Data("x".utf8))
        try await withMemoryClient(server) { client, server in
            let handle = try await client.open("/f", flags: [.read])
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await client.closeHandle(handle)
            }
            try await task.value
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func withFileClosesTheHandleWhenTheBodyThrows() async throws {
        let server = MemoryServer()
        server.setFile("/f", Data("x".utf8))
        try await withMemoryClient(server) { client, server in
            struct Failure: Error {}
            do {
                try await client.withFile("/f", flags: [.read]) { _ in throw Failure() }
                Issue.record("Expected failure")
            } catch is Failure {
            }
            #expect(server.openHandleCount == 0)
            let length = try await client.withFile("/f", flags: [.read]) { handle in
                try await client.read(handle, offset: 0, length: 10).count
            }
            #expect(length == 1)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func cancelledOpenClosesTheHandleThatArrivesLater() async throws {
        let server = MemoryServer()
        server.setFile("/f", Data("x".utf8))
        server.configure {
            $0.intercept = { request, _ in
                request.type == SFTPPacketType.open.rawValue ? .hold : .handle
            }
        }
        try await withMemoryClient(server) { client, server in
            let task = Task { try await client.open("/f", flags: [.read]) }
            await server.waitUntil { $0.heldCount == 1 }
            task.cancel()
            await expectCancellation { _ = try await task.value }
            server.releaseHeld()
            await server.waitUntil { $0.opens == 1 && $0.closes == 1 }
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func cancelledOpendirClosesTheHandleThatArrivesLater() async throws {
        let server = MemoryServer()
        server.setDirectory("/d")
        server.configure {
            $0.intercept = { request, _ in
                request.type == SFTPPacketType.opendir.rawValue ? .hold : .handle
            }
        }
        try await withMemoryClient(server) { client, server in
            let task = Task { try await client.openDirectory("/d") }
            await server.waitUntil { $0.heldCount == 1 }
            task.cancel()
            await expectCancellation { _ = try await task.value }
            server.releaseHeld()
            await server.waitUntil { $0.opendirs == 1 && $0.closes == 1 }
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func requestIDsSkipLiveSlotsAfterWrapping() throws {
        let table = PendingTable(firstID: UInt32.max)
        table.markRunning()
        let first = try table.claim()
        #expect(first.id == UInt32.max)
        let second = try table.claim()
        #expect(second.id == 1)
        table.rewind(to: 1)
        let third = try table.claim()
        #expect(third.id == 2)
    }
}

func expectError(
    _ expected: SFTPError, of body: @Sendable () async throws -> Void
) async {
    do {
        try await body()
        Issue.record("Expected \(expected)")
    } catch let error as SFTPError {
        #expect(error == expected)
    } catch {
        Issue.record("Wrong error type: \(error)")
    }
}

func expectCancellation(of body: @Sendable () async throws -> Void) async {
    do {
        try await body()
        Issue.record("Expected cancellation")
    } catch is CancellationError {
    } catch {
        Issue.record("Wrong error type: \(error)")
    }
}
