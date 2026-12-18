import Foundation
import Testing

@testable import TermosSFTP

private actor Chunks {
    private var left: [Data]
    private(set) var largestAsked = 0

    init(_ chunks: [Data]) { left = chunks }

    func next(_ maximumLength: Int) -> Data {
        largestAsked = max(largestAsked, maximumLength)
        return left.isEmpty ? Data() : left.removeFirst()
    }
}

private struct Stop: Error {}

@Suite(.timeLimit(.minutes(1))) struct SFTPSourceUploadTests {
    @Test(arguments: [true, false])
    func anOverwriteKeepsTheModeOfTheReplacedFile(_ posixRename: Bool) async throws {
        let server = MemoryServer()
        server.configure {
            if !posixRename { $0.extensions = [:] }
            $0.setFile("/a", Data("old".utf8), mode: 0o750)
        }
        try await withTransfer(server) { client, server, _ in
            let chunks = Chunks([Data("ne".utf8), Data("w".utf8)])
            let uploaded = try await client.upload(to: "/a", from: { await chunks.next($0) })
            #expect(uploaded.bytes == 3 && uploaded.attributeError == nil)
            #expect(server.fileData("/a") == Data("new".utf8))
            #expect(server.remoteMode("/a") == 0o750)
            #expect(remoteTemporaryNames(server).isEmpty)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aNewFileGetsTheRequestedModeWhateverTheServersMask() async throws {
        let server = MemoryServer()
        server.configure { $0.creationMask = 0o077 }
        try await withTransfer(server) { client, server, _ in
            let data = patternData(count: 500_000)
            let chunks = Chunks(stride(from: 0, to: data.count, by: 32 * 1024).map {
                data.subdata(in: $0..<min($0 + 32 * 1024, data.count))
            })
            try await client.upload(to: "/a", newFileMode: 0o644, from: { await chunks.next($0) })
            #expect(server.fileData("/a") == data)
            #expect(server.remoteMode("/a") == 0o644)
            #expect(await chunks.largestAsked == 32 * 1024)
        }
    }

    @Test func aRefusedPublicationLeavesTheOldFileAndNoTemporary() async throws {
        let server = MemoryServer()
        server.configure { $0.setFile("/a", Data("old".utf8)) }
        try await withTransfer(server) { client, server, _ in
            let chunks = Chunks([Data("new".utf8)])
            await #expect(throws: Stop.self) {
                try await client.upload(
                    to: "/a",
                    willPublish: { size in
                        #expect(size == 3)
                        throw Stop()
                    },
                    from: { await chunks.next($0) })
            }
            #expect(server.fileData("/a") == Data("old".utf8))
            #expect(remoteTemporaryNames(server).isEmpty)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aFailingSourceLeavesNoTemporary() async throws {
        let server = MemoryServer()
        try await withTransfer(server) { client, server, _ in
            await #expect(throws: Stop.self) {
                try await client.upload(to: "/a", from: { _ in throw Stop() })
            }
            #expect(server.entry("/a") == nil)
            #expect(remoteTemporaryNames(server).isEmpty)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func cancellingRemovesTheTemporary() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, _ in
                request.type == SFTPPacketType.write.rawValue ? .hold : .handle
            }
        }
        try await withTransfer(server) { client, server, _ in
            let task = Task {
                try await client.upload(to: "/a", from: { _ in Data(repeating: 1, count: 16) })
            }
            await server.waitUntil { $0.heldCount > 0 }
            task.cancel()
            await #expect(throws: (any Error).self) { _ = try await task.value }
            await server.waitUntil { $0.openHandleCount == 0 }
            #expect(remoteTemporaryNames(server).isEmpty)
            #expect(server.entry("/a") == nil)
        }
    }

    @Test(arguments: ["/dir", "/dir/", "/"])
    func aDirectoryOrAPathWithoutANameIsRefused(_ path: String) async throws {
        let server = MemoryServer()
        server.configure { $0.nodes["/dir"] = MemoryServer.Entry(kind: .directory, mode: 0o755) }
        try await withTransfer(server) { client, server, _ in
            await #expect(throws: SFTPError.typeMismatch(path: path)) {
                try await client.upload(to: path, from: { _ in Data() })
            }
            #expect(server.opens == 0)
        }
    }
}
