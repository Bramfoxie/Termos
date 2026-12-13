import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPUploadTests {
    private func writeLocal(_ dir: URL, _ name: String, _ data: Data, mode: UInt16 = 0o644) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    @Test func aFailedAtomicUploadLeavesTheOldFileAndNoTemporary() async throws {
        let server = MemoryServer()
        server.configure { $0.setFile("/a", Data("old".utf8)) }
        let writes = Counter()
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.write.rawValue, writes.increment() > 2 else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .failure)])
            }
        }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", patternData(count: 100_000))
            await expectServerStatus(.failure) {
                try await client.upload(
                    localURL: local, to: "/a",
                    options: SFTPTransferOptions(chunkSize: 1024, conflict: .overwrite)
                )
            }
            #expect(server.fileData("/a") == Data("old".utf8))
            #expect(remoteTemporaryNames(server).isEmpty)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func anAtomicOverwriteReplacesWithPosixRename() async throws {
        let server = MemoryServer()
        server.configure { $0.setFile("/a", Data("old".utf8)) }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", Data("new".utf8))
            let outcome = try await client.upload(
                localURL: local, to: "/a", options: SFTPTransferOptions(conflict: .overwrite)
            )
            #expect(outcome == .transferred(bytes: 3, attributeError: nil))
            #expect(server.fileData("/a") == Data("new".utf8))
            #expect(remoteTemporaryNames(server).isEmpty)
        }
    }

    @Test func anAtomicOverwriteWorksWithoutPosixRename() async throws {
        let server = MemoryServer()
        server.configure {
            $0.extensions = [:]
            $0.setFile("/a", Data("old".utf8))
        }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", Data("new".utf8))
            try await client.upload(
                localURL: local, to: "/a", options: SFTPTransferOptions(conflict: .overwrite)
            )
            #expect(server.fileData("/a") == Data("new".utf8))
            #expect(remoteTemporaryNames(server).isEmpty)
        }
    }

    @Test func failedPublicationRestoresThePreviousFileWithoutPosixRename() async throws {
        let server = MemoryServer()
        let renames = Counter()
        server.configure {
            $0.extensions = [:]
            $0.setFile("/a", Data("old".utf8))
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.rename.rawValue, renames.increment() == 2 else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .permissionDenied)])
            }
        }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", Data("new".utf8))
            await expectServerStatus(.permissionDenied) {
                try await client.upload(
                    localURL: local, to: "/a", options: SFTPTransferOptions(conflict: .overwrite)
                )
            }
            #expect(renames.value == 3)
            #expect(server.fileData("/a") == Data("old".utf8))
            #expect(remoteTemporaryNames(server).isEmpty)
        }
    }

    @Test func conflictPoliciesDecideWhatHappensToAnExistingRemoteFile() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/a", Data("old".utf8))
            $0.setDirectory("/d")
        }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", Data("new".utf8))
            await expectError(.conflict(path: "/a")) { try await client.upload(localURL: local, to: "/a") }
            #expect(server.fileData("/a") == Data("old".utf8))
            let skipped = try await client.upload(
                localURL: local, to: "/a", options: SFTPTransferOptions(conflict: .skip)
            )
            #expect(skipped == .skipped(.alreadyExists))
            #expect(server.fileData("/a") == Data("old".utf8))
            for policy in [SFTPConflictPolicy.fail, .overwrite, .skip, .resume] {
                await expectError(.typeMismatch(path: "/d")) {
                    try await client.upload(
                        localURL: local, to: "/d", options: SFTPTransferOptions(conflict: policy)
                    )
                }
            }
            #expect(server.entry("/d")?.kind != nil)
        }
    }

    @Test(arguments: [true, false])
    func anOverwriteNeverOpensTheExistingNameForWriting(_ atomic: Bool) async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/a", Data("old content".utf8))
            $0.setSymlink("/link", target: "/a")
        }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", Data("new".utf8))
            for path in ["/a", "/link"] {
                try await client.upload(
                    localURL: local, to: path, options: SFTPTransferOptions(conflict: .overwrite, atomic: atomic)
                )
            }
            let opened = server.requestLog.filter { $0.type == SFTPPacketType.open.rawValue }.compactMap(\.firstPath)
            #expect(!opened.contains("/a") && !opened.contains("/link"))
            #expect(server.fileData("/a") == Data("new".utf8))
            #expect(server.fileData("/link") == Data("new".utf8))
            if case .file? = server.entry("/link")?.kind {} else {
                Issue.record("the link should have been replaced by the new file")
            }
        }
    }

    @Test func remoteFilesAreCreatedWithTheLocalModeAndNoWider() async throws {
        let server = MemoryServer()
        try await withTransfer(server) { client, server, dir in
            let secret = try writeLocal(dir, "secret", Data("s".utf8), mode: 0o600)
            let script = try writeLocal(dir, "script", Data("s".utf8), mode: 0o755)
            let odd = try writeLocal(dir, "odd", Data("s".utf8), mode: 0o4755)
            try await client.upload(localURL: secret, to: "/secret")
            try await client.upload(localURL: script, to: "/script")
            try await client.upload(localURL: odd, to: "/odd")
            #expect(server.remoteMode("/secret") == 0o600)
            #expect(server.remoteMode("/script") == 0o644)
            #expect(server.remoteMode("/odd") == 0o644)
            try await client.upload(
                localURL: script, to: "/kept", options: SFTPTransferOptions(preserveAttributes: true)
            )
            #expect(server.remoteMode("/kept") == 0o755)
        }
    }

    @Test func aFifoIsRefusedWithoutBlocking() async throws {
        try await withTransfer { client, server, dir in
            let fifo = dir.appendingPathComponent("pipe")
            #expect(mkfifo(fifo.path, 0o600) == 0)
            await expectError(.unsupportedFileType(path: "pipe")) {
                try await client.upload(localURL: fifo, to: "/pipe")
            }
            #expect(server.entry("/pipe") == nil)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aDeviceAndADirectoryAreRefused() async throws {
        try await withTransfer { client, server, dir in
            await expectError(.unsupportedFileType(path: "null")) {
                try await client.upload(localURL: URL(fileURLWithPath: "/dev/null"), to: "/null")
            }
            await expectError(.typeMismatch(path: dir.lastPathComponent)) {
                try await client.upload(localURL: dir, to: "/dir")
            }
            #expect(server.entry("/null") == nil)
        }
    }

    @Test func timesOutsideTheProtocolRangeAreClamped() async throws {
        let server = MemoryServer()
        try await withTransfer(server) { client, server, dir in
            let old = try writeLocal(dir, "old", Data("a".utf8))
            let future = try writeLocal(dir, "future", Data("a".utf8))
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: -86_400 * 365)], ofItemAtPath: old.path
            )
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 7_000_000_000)], ofItemAtPath: future.path
            )
            let options = SFTPTransferOptions(preserveAttributes: true)
            try await client.upload(localURL: old, to: "/old", options: options)
            try await client.upload(localURL: future, to: "/future", options: options)
            #expect(server.entry("/old")?.mtime == 0)
            #expect(server.entry("/future")?.mtime == UInt32.max)
        }
    }

    @Test func refusedAttributesDoNotFailTheTransfer() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.fsetstat.rawValue else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .permissionDenied)])
            }
        }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", Data("data".utf8))
            let outcome = try await client.upload(
                localURL: local, to: "/a", options: SFTPTransferOptions(preserveAttributes: true)
            )
            guard case .transferred(let bytes, let attributeError) = outcome else {
                Issue.record("Expected a transfer")
                return
            }
            #expect(bytes == 4)
            #expect(attributeError == .serverStatus(code: .permissionDenied, message: "Failure"))
            #expect(server.fileData("/a") == Data("data".utf8))
        }
    }

    @Test func aSizeMismatchAfterTheUploadFailsAndCleansUp() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.fstat.rawValue else {
                    return .handle
                }
                return .reply([server.attributesPacket(request.id, SFTPAttributes(size: 1))])
            }
        }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", Data("data".utf8))
            await expectError(.unexpectedEndOfFile) { try await client.upload(localURL: local, to: "/a") }
            #expect(server.entry("/a") == nil)
            #expect(remoteTemporaryNames(server).isEmpty)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func cancellingRemovesTheTemporaryAndClosesTheHandle() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, _ in
                request.type == SFTPPacketType.write.rawValue ? .hold : .handle
            }
        }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", patternData(count: 200_000))
            let task = Task { try await client.upload(localURL: local, to: "/a") }
            await server.waitUntil { $0.heldCount > 0 }
            task.cancel()
            await expectCancellation { _ = try await task.value }
            await server.waitUntil { $0.openHandleCount == 0 }
            #expect(remoteTemporaryNames(server).isEmpty)
            #expect(server.entry("/a") == nil)
        }
    }

    @Test func resumeContinuesBehindTheRewoundTail() async throws {
        let bytes = patternData(count: 200_000)
        let server = MemoryServer()
        server.configure { $0.setFile("/a", Data(bytes.prefix(150_000))) }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", bytes)
            let options = SFTPTransferOptions(
                pipelineDepth: 4, chunkSize: 1024, conflict: .resume, atomic: false
            )
            try await client.upload(localURL: local, to: "/a", options: options)
            #expect(server.fileData("/a") == bytes)
            let first = server.writeRequests.map(\.offset).min()
            #expect(first == 150_000 - 4096)
        }
    }

    @Test func resumeOnAFinishedRemoteIsCompleteOrAConflict() async throws {
        let bytes = patternData(count: 5000)
        let server = MemoryServer()
        server.configure { $0.setFile("/a", bytes) }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", bytes)
            let options = SFTPTransferOptions(conflict: .resume)
            let outcome = try await client.upload(localURL: local, to: "/a", options: options)
            #expect(outcome == .skipped(.alreadyComplete))
            server.configure { $0.setFile("/a", Data(count: 10)) }
            await expectError(.conflict(path: "/a")) { try await client.upload(localURL: local, to: "/a", options: options) }
            #expect(server.fileData("/a") == Data(count: 10))
        }
    }

    @Test func resumeFindsItsAtomicPartialAndFinishesIt() async throws {
        let bytes = patternData(count: 200_000)
        let server = MemoryServer()
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", bytes)
            let modified = clampedProtocolTime(Int(try #require(
                try FileManager.default.attributesOfItem(atPath: local.path)[.modificationDate] as? Date
            ).timeIntervalSince1970))
            let partial = PartialName.deterministic(
                for: Data("a".utf8), source: Data("/a".utf8), size: 200_000, modified: modified
            )
            server.configure {
                $0.setFile("/" + String(decoding: partial, as: UTF8.self), Data(bytes.prefix(120_000)))
            }
            try await client.upload(
                localURL: local, to: "/a", options: SFTPTransferOptions(conflict: .resume)
            )
            #expect(server.fileData("/a") == bytes)
            #expect(remoteTemporaryNames(server).isEmpty)
        }
    }

    @Test func aFailedResumableUploadKeepsItsPartial() async throws {
        let server = MemoryServer()
        let writes = Counter()
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.write.rawValue, writes.increment() > 2 else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .failure)])
            }
        }
        try await withTransfer(server) { client, server, dir in
            let local = try writeLocal(dir, "source", patternData(count: 100_000))
            await expectServerStatus(.failure) {
                try await client.upload(
                    localURL: local, to: "/a",
                    options: SFTPTransferOptions(chunkSize: 1024, conflict: .resume)
                )
            }
            #expect(remoteTemporaryNames(server).count == 1)
            #expect(server.entry("/a") == nil)
        }
    }

    @Test func chunkSizeIsLimitedToWhatTheServerAccepts() async throws {
        let largest = Counter()
        for limited in [true, false] {
            let server = MemoryServer()
            server.configure {
                if !limited {
                    $0.extensions = [:]
                }
                $0.intercept = { request, _ in
                    if request.type == SFTPPacketType.write.rawValue {
                        var reader = SFTPReader(request.body)
                        _ = try? reader.readStringBytes()
                        _ = try? reader.readUInt64()
                        largest.raise(to: (try? reader.readStringBytes().count) ?? 0)
                    }
                    return .handle
                }
            }
            try await withTransfer(server) { client, _, dir in
                let local = try writeLocal(dir, "source", patternData(count: 600_000))
                try await client.upload(
                    localURL: local, to: "/a", options: SFTPTransferOptions(chunkSize: 8 * 1024 * 1024)
                )
            }
            #expect(largest.maximum == (limited ? 65_536 : SFTPProtocol.maximumWriteLength))
        }
    }

    @Test func progressCountsFilesAndBytes() async throws {
        try await withTransfer { client, _, dir in
            let local = try writeLocal(dir, "source", patternData(count: 300_000))
            let (stream, continuation) = SFTPClient.makeProgressStream()
            try await client.upload(localURL: local, to: "/a", progress: continuation)
            var updates: [SFTPTransferProgress] = []
            for await update in stream {
                updates.append(update)
            }
            let last = try #require(updates.last)
            #expect(last.completedBytes == 300_000)
            #expect(last.totalBytes == 300_000)
            #expect(last.completedFiles == 1)
            #expect(last.isTotalFinal)
            #expect(updates.map(\.completedBytes).isMonotonic)
        }
    }

    @Test func aSymlinkToAFileIsUploadedAsThatFile() async throws {
        try await withTransfer { client, server, dir in
            let real = try writeLocal(dir, "real", Data("content".utf8))
            let link = dir.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: real.path)
            try await client.upload(localURL: link, to: "/copy")
            #expect(server.fileData("/copy") == Data("content".utf8))
        }
    }
}
