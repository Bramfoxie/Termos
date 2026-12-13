import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPLimitsTests {
    private func isLimitsRequest(_ request: MemoryServer.Request) -> Bool {
        request.type == SFTPPacketType.extended.rawValue
            && String(decoding: request.body, as: UTF8.self).contains("limits@openssh.com")
    }

    private func longestRead(_ server: MemoryServer) -> Int {
        server.requestLog.compactMap { readRequest($0)?.length }.map(Int.init).max() ?? 0
    }

    @Test func concurrentFirstTransfersShareOneLimitsLookup() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/a", patternData(count: 20_000))
            $0.setFile("/b", patternData(count: 20_000))
            $0.limitValues = [262_144, 1000, 1000, 1024]
            $0.intercept = { [self] request, _ in isLimitsRequest(request) ? .hold : .handle }
        }
        try await withTransfer(server) { client, server, dir in
            let first = Task { try await client.download(remotePath: "/a", to: dir.appendingPathComponent("a")) }
            await server.waitUntil { $0.heldCount == 1 }
            let second = Task { try await client.download(remotePath: "/b", to: dir.appendingPathComponent("b")) }
            for _ in 0..<500 { await Task.yield() }
            server.configure { $0.intercept = nil }
            server.releaseHeld()
            _ = try await first.value
            _ = try await second.value
            #expect(longestRead(server) <= 1000)
            #expect(server.requestTypes.filter { $0 == SFTPPacketType.extended.rawValue }.count == 1)
        }
    }

    @Test func aCancelledFirstCallerDoesNotDisableTheLimits() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/a", patternData(count: 20_000))
            $0.limitValues = [262_144, 1000, 1000, 1024]
            $0.intercept = { [self] request, _ in isLimitsRequest(request) ? .hold : .handle }
        }
        try await withTransfer(server) { client, server, dir in
            let first = Task { try await client.download(remotePath: "/a", to: dir.appendingPathComponent("a")) }
            await server.waitUntil { $0.heldCount == 1 }
            first.cancel()
            await expectCancellation { _ = try await first.value }
            server.configure { $0.intercept = nil }
            server.releaseHeld()
            try await client.download(remotePath: "/a", to: dir.appendingPathComponent("again"))
            #expect(longestRead(server) <= 1000)
        }
    }

    @Test func theAdvertisedPacketLengthBoundsTheChunk() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/a", patternData(count: 20_000))
            $0.limitValues = [2048, 0, 0, 1024]
        }
        try await withTransfer(server) { client, server, dir in
            try await client.download(remotePath: "/a", to: dir.appendingPathComponent("a"))
            #expect(longestRead(server) <= 2048 - SFTPClient.packetHeaderAllowance)
            let source = dir.appendingPathComponent("source")
            try writeLocalFile(at: source, bytes: patternData(count: 20_000))
            try await client.upload(localURL: source, to: "/up")
            #expect(server.writeRequests.map(\.count).max() ?? 0 <= 2048 - SFTPClient.packetHeaderAllowance)
        }
    }

    @Test func anOversizedFieldIsRefusedWithoutCopyingIt() async throws {
        var writer = SFTPWriter()
        writer.writeBytes(Data(count: 5_000_000))
        #expect(writer.data.count < 100)
        #expect(writer.oversizedLength == 5_000_000)
        try await withMemoryClient { client, _ in
            await expectError(.requestTooLarge(length: 5_000_000)) {
                try await client.remove(SFTPPath(bytes: Data(count: 5_000_000)))
            }
            await expectError(.requestTooLarge(length: 5_000_000)) {
                _ = try await client.extendedRequest("x@example.com", payload: Data(count: 5_000_000))
            }
            _ = try await client.stat("/")
        }
    }

    @Test func anOKStatusWhereDataOrNamesAreExpectedIsRefused() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/f", Data("abc".utf8))
            $0.setDirectory("/d")
            $0.intercept = { request, server in
                let type = request.type
                if type == SFTPPacketType.read.rawValue || type == SFTPPacketType.readdir.rawValue {
                    return .reply([server.statusPacket(request.id, .ok)])
                }
                return .handle
            }
        }
        try await withMemoryClient(server) { client, _ in
            let file = try await client.open("/f", flags: [.read])
            await expectError(.unexpectedResponse) { _ = try await client.read(file, offset: 0, length: 3) }
            try await client.closeHandle(file)
            await expectError(.unexpectedResponse) { _ = try await client.contentsOfDirectory(at: "/d") }
        }
    }
}
