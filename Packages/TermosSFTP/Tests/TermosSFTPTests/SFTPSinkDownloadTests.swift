import Foundation
import Testing

@testable import TermosSFTP

private actor Sink {
    private(set) var bytes = Data()
    private(set) var sizes: [UInt64?] = []

    func start(_ size: UInt64?) { sizes.append(size) }
    func write(_ chunk: Data) { bytes.append(chunk) }
}

private actor ReadBudget {
    private var left: Int

    init(_ reads: Int) { left = reads }

    func spend() throws {
        guard left > 0 else { throw Stop() }
        left -= 1
    }
}

private struct Stop: Error {}

/// Makes stat and fstat report `size` for every file.
private func listing(_ server: MemoryServer, size: UInt64) {
    server.configure {
        $0.intercept = { request, server in
            guard request.type == SFTPPacketType.stat.rawValue || request.type == SFTPPacketType.fstat.rawValue else {
                return .handle
            }
            return .reply([server.attributesPacket(request.id, SFTPAttributes(size: size, permissions: 0o100644))])
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct SFTPSinkDownloadTests {
    @Test func aFileArrivesWholeAndInOrder() async throws {
        let server = MemoryServer()
        let data = patternData(count: 500_000)
        server.configure {
            $0.setFile("/a", data)
            $0.maxReadChunk = 10_000
        }
        try await withTransfer(server) { client, server, _ in
            let sink = Sink()
            let bytes = try await client.download(
                remotePath: "/a", willStart: { await sink.start($0) }, into: { await sink.write($0) })
            #expect(bytes == UInt64(data.count))
            #expect(await sink.bytes == data)
            #expect(await sink.sizes == [UInt64(data.count)])
            #expect(server.openHandleCount == 0)
        }
    }

    @Test(arguments: [0, 100])
    func aFileLongerThanItsListedSizeArrivesWhole(_ size: Int) async throws {
        let server = MemoryServer()
        let data = patternData(count: 100_000)
        server.configure {
            $0.setFile("/a", data)
            $0.maxReadChunk = 4096
        }
        listing(server, size: UInt64(size))
        try await withTransfer(server) { client, server, _ in
            let sink = Sink()
            let bytes = try await client.download(remotePath: "/a", into: { await sink.write($0) })
            #expect(bytes == UInt64(data.count))
            #expect(await sink.bytes == data)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aFileThatEndsBeforeItsListedSizeFails() async throws {
        let server = MemoryServer()
        server.setFile("/a", Data("short".utf8))
        listing(server, size: 1000)
        try await withTransfer(server) { client, server, _ in
            await #expect(throws: SFTPError.sizeMismatch(path: "/a", expected: 1000, actual: 5)) {
                try await client.download(remotePath: "/a", into: { _ in })
            }
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aDirectoryIsRefusedWithoutBeingOpened() async throws {
        let server = MemoryServer()
        server.setDirectory("/dir")
        try await withTransfer(server) { client, server, _ in
            await #expect(throws: SFTPError.typeMismatch(path: "/dir")) {
                try await client.download(remotePath: "/dir", into: { _ in })
            }
            #expect(server.opens == 0)
        }
    }

    @Test func refusingTheSizeOpensNothing() async throws {
        let server = MemoryServer()
        server.setFile("/a", Data("content".utf8))
        try await withTransfer(server) { client, server, _ in
            await #expect(throws: Stop.self) {
                try await client.download(remotePath: "/a", willStart: { _ in throw Stop() }, into: { _ in })
            }
            #expect(server.opens == 0)
        }
    }

    @Test(arguments: [0, 3])
    func stoppingTheReadsSendsNoMoreAndClosesTheHandle(_ allowed: Int) async throws {
        let server = MemoryServer()
        server.setFile("/a", patternData(count: 1_000_000))
        try await withTransfer(server) { client, server, _ in
            let budget = ReadBudget(allowed)
            await #expect(throws: Stop.self) {
                try await client.download(remotePath: "/a", willRead: { try await budget.spend() }, into: { _ in })
            }
            await server.waitUntil { $0.openHandleCount == 0 }
            #expect(server.reads <= allowed)
        }
    }

    @Test func aFailedWriteEndsTheDownload() async throws {
        let server = MemoryServer()
        server.setFile("/a", patternData(count: 1_000_000))
        try await withTransfer(server) { client, server, _ in
            await #expect(throws: Stop.self) {
                try await client.download(remotePath: "/a", into: { _ in throw Stop() })
            }
            await server.waitUntil { $0.openHandleCount == 0 }
        }
    }
}
