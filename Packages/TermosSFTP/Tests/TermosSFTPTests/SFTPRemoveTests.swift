import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPRemoveTests {
    private func tree(_ server: MemoryServer) {
        server.configure {
            $0.setDirectory("/t")
            $0.setFile("/t/a.txt", Data("a".utf8))
            $0.setDirectory("/t/sub")
            $0.setFile("/t/sub/b.txt", Data("b".utf8))
            $0.setDirectory("/t/sub/deep")
            $0.setFile("/t/sub/deep/c.txt", Data("c".utf8))
        }
    }

    @Test func aTreeIsRemovedWithItsContents() async throws {
        let server = MemoryServer()
        tree(server)
        try await withMemoryClient(server) { client, server in
            let summary = try await client.removeTree("/t/")
            #expect(summary.isComplete)
            #expect(summary.removedFiles == 3)
            #expect(summary.removedDirectories == 3)
            #expect(server.entry("/t") == nil)
            #expect(server.nodes.count == 1)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aLinkIsRemovedAndNeverFollowed() async throws {
        let server = MemoryServer()
        tree(server)
        server.configure {
            $0.setDirectory("/keep")
            $0.setFile("/keep/precious", Data("p".utf8))
            $0.setSymlink("/t/link", target: "/keep")
        }
        try await withMemoryClient(server) { client, server in
            let summary = try await client.removeTree("/t")
            #expect(summary.isComplete)
            #expect(server.fileData("/keep/precious") == Data("p".utf8))
            #expect(server.entry("/t") == nil)
            let single = try await client.removeTree("/keep")
            #expect(single.removedDirectories >= 1)
        }
    }

    @Test func aSingleFileAndALinkRootAreRemoved() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/f", Data())
            $0.setSymlink("/l", target: "/f")
        }
        try await withMemoryClient(server) { client, server in
            let link = try await client.removeTree("/l")
            #expect(link.removedFiles == 1)
            #expect(server.entry("/f") != nil)
            let file = try await client.removeTree("/f")
            #expect(file.removedFiles == 1)
            #expect(server.entry("/f") == nil)
        }
    }

    @Test func aFailedEntryKeepsItsDirectoriesAndTheRestGoesOn() async throws {
        let server = MemoryServer()
        tree(server)
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.remove.rawValue, request.firstPath == "/t/sub/deep/c.txt" else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .permissionDenied)])
            }
        }
        try await withMemoryClient(server) { client, server in
            let summary = try await client.removeTree("/t")
            #expect(summary.failed.map(\.path).contains("/t/sub/deep/c.txt"))
            #expect(summary.failed.map(\.path).contains("/t/sub/deep"))
            #expect(summary.failed.map(\.path).contains("/t/sub"))
            #expect(summary.failed.map(\.path).contains("/t"))
            #expect(server.entry("/t/a.txt") == nil)
            #expect(server.entry("/t/sub/b.txt") == nil)
            #expect(server.entry("/t/sub/deep/c.txt") != nil)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func hostileNamesFailTheirEntryOnly() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            $0.setFile("/t/good", Data())
            $0.setFile("/evil", Data())
            $0.listingOverrides["/t"] = [
                MemoryServer.ListedEntry(name: "good", attributes: SFTPAttributes(size: 0, permissions: 0o100644)),
                MemoryServer.ListedEntry(name: "../evil", attributes: SFTPAttributes(size: 0, permissions: 0o100644)),
            ]
        }
        try await withMemoryClient(server) { client, server in
            let summary = try await client.removeTree("/t")
            #expect(summary.failed.map(\.path) == ["/t/../evil", "/t"])
            #expect(server.entry("/evil") != nil)
            #expect(server.entry("/t/good") == nil)
        }
    }

    @Test func theDepthLimitStopsTheDescent() async throws {
        let server = MemoryServer()
        tree(server)
        try await withMemoryClient(server) { client, server in
            let summary = try await client.removeTree("/t", maximumDepth: 2)
            #expect(summary.failed.map(\.path).contains("/t/sub/deep"))
            #expect(server.entry("/t/sub/deep/c.txt") != nil)
        }
    }

    @Test func cancellingClosesTheDirectoryHandle() async throws {
        let server = MemoryServer()
        tree(server)
        server.configure { $0.intercept = { request, _ in request.type == SFTPPacketType.readdir.rawValue ? .hold : .handle } }
        try await withMemoryClient(server) { client, server in
            let task = Task { try await client.removeTree("/t") }
            await server.waitUntil { $0.heldCount > 0 }
            task.cancel()
            await expectCancellation { _ = try await task.value }
            await server.waitUntil { $0.openHandleCount == 0 }
        }
    }

    @Test func withClientClosesTheChannelOnEveryPath() async throws {
        let server = MemoryServer()
        let value = try await SFTPClient.withClient(channel: server) { client in
            try await client.stat("/").permissions
        }
        #expect(value != nil)
        #expect(server.channelClosed)
        let failing = MemoryServer()
        do {
            _ = try await SFTPClient.withClient(channel: failing) { client -> Int in
                _ = try await client.stat("/missing")
                return 1
            }
            Issue.record("Expected a failure")
        } catch {}
        #expect(failing.channelClosed)
        let mute = MemoryServer()
        mute.disconnect()
        await expectError(.connectionLost) { _ = try await SFTPClient.withClient(channel: mute) { _ in 1 } }
        #expect(mute.channelClosed)
    }
}
