import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPDirectoryTests {
    private func populated(_ count: Int, batch: Int = 100) -> MemoryServer {
        let server = MemoryServer()
        server.setDirectory("/d")
        for index in 0..<count {
            server.setFile("/d/f\(String(format: "%03d", index))", Data("x".utf8))
        }
        server.configure { $0.readdirBatch = batch }
        return server
    }

    private func namePacket(_ id: UInt32, names: [String]) -> Data {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.name.rawValue)
        writer.writeUInt32(id)
        writer.writeUInt32(UInt32(names.count))
        for name in names {
            writer.writeString(name)
            writer.writeString("longname")
            writer.writeAttributes(SFTPAttributes(size: 1, permissions: 0o100644))
        }
        var packet = Data()
        let length = UInt32(writer.data.count)
        packet.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)])
        packet.append(writer.data)
        return packet
    }

    @Test func aListingThatNeverEndsFailsWithATypedErrorAndClosesTheHandle() async throws {
        let server = MemoryServer()
        let batch = (0..<10).map { "n\($0)" }
        server.configure {
            $0.setDirectory("/d")
            $0.intercept = { [self] request, _ in
                request.type == SFTPPacketType.readdir.rawValue
                    ? .reply([namePacket(request.id, names: batch)]) : .handle
            }
        }
        try await withMemoryClient(server) { client, server in
            await expectError(.directoryTooLarge(path: "/d")) {
                _ = try await client.contentsOfDirectory(at: "/d", limit: 1000)
            }
            #expect(server.readdirs <= 101)
            #expect(server.openDirectoryHandleCount == 0)
        }
    }

    @Test func aListingOfEmptyBatchesNeverEndsEither() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/d")
            $0.intercept = { [self] request, _ in
                request.type == SFTPPacketType.readdir.rawValue
                    ? .reply([namePacket(request.id, names: [])]) : .handle
            }
        }
        try await withMemoryClient(server) { client, server in
            await expectError(.directoryTooLarge(path: "/d")) { _ = try await client.contentsOfDirectory(at: "/d") }
            #expect(server.openDirectoryHandleCount == 0)
        }
    }

    @Test func theEntryLimitCountsWhatTheServerSent() async throws {
        try await withMemoryClient(populated(10, batch: 3)) { client, server in
            let all = try await client.contentsOfDirectory(at: "/d", limit: 10)
            #expect(all.count == 10)
            await expectError(.directoryTooLarge(path: "/d")) {
                _ = try await client.contentsOfDirectory(at: "/d", limit: 9)
            }
            #expect(server.openDirectoryHandleCount == 0)
        }
    }

    @Test func closeDuringOpenDiscardsTheLateDirectoryHandle() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, _ in
                request.type == SFTPPacketType.opendir.rawValue ? .hold : .handle
            }
        }
        try await withMemoryClient(server) { client, server in
            let iterator = client.directoryEntries(at: "/").makeAsyncIterator()
            let read = Task { try await iterator.next() }
            await server.waitUntil { $0.heldCount == 1 }
            await iterator.close()
            #expect(server.releaseHeld() == 1)
            let entry = try await read.value
            #expect(entry == nil)
            #expect(server.openDirectoryHandleCount == 0)
        }
    }

    @Test func breakingOutOfTheLoopClosesTheHandle() async throws {
        try await withMemoryClient(populated(10, batch: 2)) { client, server in
            for try await entry in client.directoryEntries(at: "/d") {
                #expect(entry.filename == "f000")
                break
            }
            await server.waitUntil { $0.openHandleCount == 0 }
            #expect(server.opendirs == 1)
            #expect(server.closes == 1)
        }
    }

    @Test func cancellingTheConsumerClosesTheHandle() async throws {
        let server = populated(10, batch: 2)
        server.configure {
            $0.intercept = { request, server in
                request.type == SFTPPacketType.readdir.rawValue && server.readdirs >= 1
                    ? .hold : .handle
            }
        }
        try await withMemoryClient(server) { client, server in
            let task = Task {
                var count = 0
                for try await _ in client.directoryEntries(at: "/d") {
                    count += 1
                }
                return count
            }
            await server.waitUntil { $0.heldCount == 1 }
            task.cancel()
            await expectCancellation { _ = try await task.value }
            await server.waitUntil { $0.openHandleCount == 0 }
            #expect(server.closes == 1)
        }
    }

    @Test func aFailureInTheMiddleClosesTheHandle() async throws {
        let server = populated(10, batch: 2)
        server.configure {
            $0.intercept = { request, server in
                request.type == SFTPPacketType.readdir.rawValue && server.readdirs >= 2
                    ? .reply([server.statusPacket(request.id, .permissionDenied)]) : .handle
            }
        }
        try await withMemoryClient(server) { client, server in
            do {
                _ = try await client.contentsOfDirectory(at: "/d")
                Issue.record("Expected a failure")
            } catch let error as SFTPError {
                #expect(error.code == "sftp.permissionDenied")
            }
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aFailingCloseDoesNotFailACompleteListing() async throws {
        let server = populated(3)
        server.configure {
            $0.intercept = { request, server in
                request.type == SFTPPacketType.close.rawValue
                    ? .reply([server.statusPacket(request.id, .failure)]) : .handle
            }
        }
        try await withMemoryClient(server) { client, _ in
            let entries = try await client.contentsOfDirectory(at: "/d")
            #expect(entries.count == 3)
        }
    }

    @Test func listingReadsOneBatchAtATime() async throws {
        try await withMemoryClient(populated(10, batch: 2)) { client, server in
            var iterator = client.directoryEntries(at: "/d").makeAsyncIterator()
            _ = try await iterator.next()
            #expect(server.readdirs == 1)
            _ = try await iterator.next()
            #expect(server.readdirs == 1)
            _ = try await iterator.next()
            #expect(server.readdirs == 2)
            await iterator.close()
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func batchesFollowTheServer() async throws {
        try await withMemoryClient(populated(5, batch: 2)) { client, _ in
            var sizes: [Int] = []
            for try await batch in client.directoryBatches(at: "/d") {
                sizes.append(batch.count)
            }
            #expect(sizes == [2, 2, 1])
        }
    }

    @Test func dotEntriesAreHiddenAndHostileNamesFail() async throws {
        for hostile in ["a/b", "", "a\0b"] {
            let server = MemoryServer()
            server.setDirectory("/d")
            server.configure {
                $0.listingOverrides["/d"] = [
                    .init(name: ".", attributes: SFTPAttributes()),
                    .init(name: "..", attributes: SFTPAttributes()),
                    .init(name: SFTPPath(hostile), attributes: SFTPAttributes()),
                ]
            }
            try await withMemoryClient(server) { client, server in
                do {
                    _ = try await client.contentsOfDirectory(at: "/d")
                    Issue.record("Expected pathEscapesBase for \(hostile.debugDescription)")
                } catch let error as SFTPError {
                    #expect(error.code == "sftp.pathEscapesBase")
                }
                #expect(server.openHandleCount == 0)
            }
        }
    }

    @Test func namesThatAreNotUTF8SurviveTheListing() async throws {
        let raw = SFTPPath(bytes: Data([0x63, 0x61, 0x66, 0xE9]))
        let server = MemoryServer()
        server.setDirectory("/d")
        server.configure {
            $0.listingOverrides["/d"] = [.init(name: raw, attributes: SFTPAttributes(size: 3))]
        }
        try await withMemoryClient(server) { client, _ in
            let entries = try await client.contentsOfDirectory(at: "/d")
            #expect(entries.map(\.name) == [raw])
        }
    }
}
