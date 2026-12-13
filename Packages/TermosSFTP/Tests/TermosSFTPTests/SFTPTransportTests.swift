import Foundation
import Testing

@testable import TermosSFTP

/// Cancellation accounting and deadlines of the request queue.
@Suite(.timeLimit(.minutes(1))) struct SFTPTransportTests {
    private func count(_ server: MemoryServer, _ type: SFTPPacketType) -> Int {
        server.requestTypes.filter { $0 == type.rawValue }.count
    }

    @Test func cancelledMutationsThatNeverStartedAreNotSent() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/f0", Data())
            $0.setFile("/f1", Data())
            $0.setFile("/f2", Data())
        }
        try await withMemoryClient(server) { client, server in
            server.blockWrites()
            let first = Task { try await client.remove("/f0") }
            await server.waitUntil { $0.blockedWriteCount == 1 }
            let second = Task { try await client.remove("/f1") }
            let third = Task { try await client.remove("/f2") }
            while client.transportBacklog.queued < 2 { await Task.yield() }
            second.cancel()
            third.cancel()
            await expectCancellation { try await second.value }
            await expectCancellation { try await third.value }
            #expect(client.transportBacklog.queued == 0)
            first.cancel()
            await expectError(.cancelledAfterSend) { try await first.value }
            server.releaseWrites()
            _ = try await client.stat("/")
            #expect(count(server, .remove) == 1)
            #expect(server.entry("/f1") != nil)
            #expect(server.entry("/f2") != nil)
        }
    }

    @Test func aRequestFromAnAlreadyCancelledTaskNeverReachesTheWire() async throws {
        let server = MemoryServer()
        server.configure { $0.setFile("/f", Data()) }
        try await withMemoryClient(server) { client, server in
            let task = Task {
                while !Task.isCancelled {
                    await Task.yield()
                }
                try await client.remove("/f")
            }
            task.cancel()
            await expectCancellation { try await task.value }
            _ = try await client.stat("/")
            #expect(count(server, .remove) == 0)
            #expect(server.entry("/f") != nil)
        }
    }

    @Test func aCancelledRequestKeepsItsPermitUntilItsBytesAreOut() async throws {
        let server = MemoryServer()
        try await withMemoryClient(server, configuration: SFTPClientConfiguration(maximumOutstandingRequests: 1)) {
            client, server in
            server.blockWrites()
            let first = Task { try await client.stat("/") }
            await server.waitUntil { $0.blockedWriteCount == 1 }
            first.cancel()
            await expectCancellation { _ = try await first.value }
            let second = Task { try await client.stat("/") }
            while client.transportBacklog.waiting < 1 { await Task.yield() }
            #expect(client.transportBacklog.queued == 0)
            server.releaseWrites()
            _ = try await second.value
            #expect(client.transportBacklog.outstanding == 0)
        }
    }

    @Test func cancelledHandleRequestsStayCountedUntilTheServerAnswers() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/a", Data())
            $0.intercept = { request, _ in request.type == SFTPPacketType.open.rawValue ? .hold : .handle }
        }
        try await withMemoryClient(server, configuration: SFTPClientConfiguration(maximumOutstandingRequests: 2)) {
            client, server in
            let first = Task { _ = try await client.open("/a", flags: [.read]) }
            let second = Task { _ = try await client.open("/a", flags: [.read]) }
            await server.waitUntil { $0.heldCount == 2 }
            first.cancel()
            second.cancel()
            await expectCancellation { try await first.value }
            await expectCancellation { try await second.value }
            let third = Task { try await client.open("/a", flags: [.read]) }
            while client.transportBacklog.waiting < 1 { await Task.yield() }
            #expect(server.heldCount == 2)
            server.configure { $0.intercept = nil }
            server.releaseHeld()
            let handle = try await third.value
            try await client.closeHandle(handle)
            await server.waitUntil { $0.closes == 3 }
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aBlockedChannelWriteTimesOutEvenWhenNoRequestIsWaiting() async throws {
        let server = MemoryServer()
        try await withMemoryClient(
            server, configuration: SFTPClientConfiguration(stallTimeout: .milliseconds(200))
        ) { client, server in
            server.blockWrites()
            let task = Task { try await client.stat("/") }
            await server.waitUntil { $0.blockedWriteCount == 1 }
            task.cancel()
            await expectCancellation { _ = try await task.value }
            await server.waitUntil { $0.channelClosed }
            await expectError(.timedOut) { _ = try await client.stat("/") }
        }
    }

    @Test func aRequestWithoutAnAnswerTimesOutWhileOtherRepliesKeepArriving() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, _ in request.firstPath == "/stuck" ? .drop : .handle }
        }
        try await withMemoryClient(
            server, configuration: SFTPClientConfiguration(stallTimeout: .milliseconds(400))
        ) { client, server in
            let finished = Counter()
            let stuck = Task { () -> SFTPError? in
                defer { finished.increment() }
                do {
                    _ = try await client.stat("/stuck")
                    return nil
                } catch {
                    return error as? SFTPError
                }
            }
            for _ in 0..<500 where finished.value == 0 {
                _ = try? await client.stat("/")
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(finished.value == 1)
            #expect(await stuck.value == .timedOut)
        }
    }

    @Test func aRequestSentAfterAnIdleSpellGetsItsFullDeadline() async throws {
        let server = MemoryServer()
        server.configure { $0.intercept = { _, _ in .hold } }
        try await withMemoryClient(
            server, configuration: SFTPClientConfiguration(stallTimeout: .milliseconds(400))
        ) { client, server in
            try await Task.sleep(for: .milliseconds(600))
            let task = Task { try await client.stat("/") }
            await server.waitUntil { $0.heldCount == 1 }
            try await Task.sleep(for: .milliseconds(150))
            server.configure { $0.intercept = nil }
            server.releaseHeld()
            _ = try await task.value
        }
    }

    @Test func aConditionThatNeverComesTrueEndsTheWaitAsAFailure() async {
        let server = MemoryServer()
        await withKnownIssue {
            await server.waitUntil(timeout: .milliseconds(50)) { _ in false }
        }
        await server.waitUntil { _ in true }
    }
}
