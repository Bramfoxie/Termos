import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPResumeTests {
    private let size = 200_000
    private let modified: UInt32 = 1_500_000_000

    private func server(_ bytes: Data) -> MemoryServer {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/a", bytes)
            $0.nodes["/a"]?.mtime = modified
        }
        return server
    }

    private func options(
        identity: String? = "alice@host:22", depth: Int = 4, preserve: Bool = false, atomic: Bool = true
    ) -> SFTPTransferOptions {
        SFTPTransferOptions(
            pipelineDepth: depth, chunkSize: 1024, conflict: .resume, atomic: atomic,
            preserveAttributes: preserve, resumeIdentity: identity
        )
    }

    private func key(_ identity: String = "alice@host:22", local: String? = nil) -> ResumeKey {
        ResumeKey(identity: identity, path: Data("/a".utf8), size: UInt64(size), modified: modified, local: local)
    }

    private func failReads(_ server: MemoryServer, after count: Int) {
        let reads = Counter()
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.read.rawValue, reads.increment() > count else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .failure)])
            }
        }
    }

    private func partialFiles(_ dir: URL) throws -> [String] {
        try localNames(dir).filter { $0.hasSuffix(".sftp-resume") }
    }

    private func moved(_ outcome: SFTPTransferOutcome) -> UInt64? {
        if case .transferred(let bytes, _) = outcome {
            return bytes
        }
        return nil
    }

    @Test func resumeNeedsAnIdentityEverywhere() async throws {
        let bytes = patternData(count: 5000)
        try await withTransfer(server(bytes)) { client, _, dir in
            let target = dir.appendingPathComponent("target")
            let local = dir.appendingPathComponent("local")
            try bytes.write(to: local)
            for identity in [nil, ""] as [String?] {
                await expectError(.resumeIdentityRequired) {
                    try await client.download(remotePath: "/a", to: target, options: options(identity: identity))
                }
                await expectError(.resumeIdentityRequired) {
                    try await client.upload(localURL: local, to: "/b", options: options(identity: identity))
                }
                await expectError(.resumeIdentityRequired) {
                    try await client.downloadDirectory(remotePath: "/", to: target, options: options(identity: identity))
                }
                await expectError(.resumeIdentityRequired) {
                    try await client.uploadDirectory(localURL: dir, to: "/b", options: options(identity: identity))
                }
            }
            #expect(try localNames(dir) == ["local"])
        }
    }

    @Test func oversizedResumeRecordsAreRejectedBeforeCreatingSidecars() async throws {
        let bytes = Data("payload".utf8)
        let oversized = options(identity: String(repeating: "x", count: ResumeKey.maximumRecordSize))
        try await withTransfer(server(bytes)) { client, server, dir in
            let (source, _) = try writeLocal(dir, bytes)
            let target = dir.appendingPathComponent("target")
            do {
                try await client.download(remotePath: "/a", to: target, options: oversized)
                Issue.record("Expected the download record to be rejected")
            } catch SFTPError.requestTooLarge(let length) {
                #expect(length > ResumeKey.maximumRecordSize)
            }
            do {
                try await client.upload(localURL: source, to: "/up", options: oversized)
                Issue.record("Expected the upload record to be rejected")
            } catch SFTPError.requestTooLarge(let length) {
                #expect(length > ResumeKey.maximumRecordSize)
            }
            #expect(try localNames(dir) == ["source"])
            #expect(Set(server.nodes.keys) == ["/", "/a"])
        }
    }

    @Test func aDownloadContinuesItsOwnPartialBehindTheRewoundTail() async throws {
        let bytes = patternData(count: size)
        let server = server(bytes)
        failReads(server, after: 40)
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("target")
            await expectServerStatus(.failure) {
                try await client.download(remotePath: "/a", to: target, options: options(depth: 1))
            }
            #expect(try partialFiles(dir).count == 1)
            server.configure { $0.intercept = nil }
            let outcome = try await client.download(remotePath: "/a", to: target, options: options())
            #expect(try Data(contentsOf: target) == bytes)
            #expect(try localNames(dir) == ["target"])
            #expect(moved(outcome) == UInt64(size) - (40 * 1024 - 4 * 1024))
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aPartialWhoseTailDiffersFromTheSourceStartsAgain() async throws {
        let bytes = patternData(count: size)
        let server = server(bytes)
        failReads(server, after: 40)
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("target")
            await expectServerStatus(.failure) {
                try await client.download(remotePath: "/a", to: target, options: options(depth: 1))
            }
            let partial = dir.appendingPathComponent(try #require(try partialFiles(dir).first))
            let handle = try FileHandle(forUpdating: partial)
            try handle.seek(toOffset: 40 * 1024 - 10)
            try handle.write(contentsOf: Data([0xFF]))
            try handle.close()
            server.configure { $0.intercept = nil }
            let outcome = try await client.download(remotePath: "/a", to: target, options: options())
            #expect(try Data(contentsOf: target) == bytes)
            #expect(moved(outcome) == UInt64(size))
        }
    }

    @Test func aPartialOfAnotherIdentityIsNeitherUsedNorTouched() async throws {
        let bytes = patternData(count: size)
        let server = server(bytes)
        failReads(server, after: 40)
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("target")
            await expectServerStatus(.failure) {
                try await client.download(remotePath: "/a", to: target, options: options(depth: 1))
            }
            let before = try partialFiles(dir)
            server.configure { $0.intercept = nil }
            let outcome = try await client.download(
                remotePath: "/a", to: target, options: options(identity: "bob@other:22")
            )
            #expect(moved(outcome) == UInt64(size))
            #expect(try partialFiles(dir) == before)
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test func aFileAtTheStagingNameWithoutOurRecordIsLeftAlone() async throws {
        let bytes = patternData(count: size)
        try await withTransfer(server(bytes)) { client, _, dir in
            let name = String(decoding: key().stagingName(for: Data("target".utf8)), as: UTF8.self)
            let foreign = dir.appendingPathComponent(name)
            try Data("not ours".utf8).write(to: foreign)
            await expectError(.conflict(path: "target")) {
                try await client.download(
                    remotePath: "/a", to: dir.appendingPathComponent("target"), options: options()
                )
            }
            #expect(try Data(contentsOf: foreign) == Data("not ours".utf8))
            #expect(try localNames(dir) == [name])
        }
    }

    @Test func aPartialHeldByAnotherTransferIsRefused() async throws {
        let bytes = patternData(count: size)
        let server = server(bytes)
        failReads(server, after: 40)
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("target")
            await expectServerStatus(.failure) {
                try await client.download(remotePath: "/a", to: target, options: options(depth: 1))
            }
            server.configure { $0.intercept = nil }
            let directory = try LocalDirectory.open(path: dir.path)
            let name = Data(try #require(try partialFiles(dir).first).utf8)
            let holder = try directory.openFile(name, flags: O_RDWR)
            #expect(try holder.lockExclusively())
            await expectError(.partialInUse(path: "target")) {
                try await client.download(remotePath: "/a", to: target, options: options())
            }
            try holder.close()
            _ = try await client.download(remotePath: "/a", to: target, options: options())
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test func aFinishedTargetIsAConflictWhateverItsSize() async throws {
        let bytes = patternData(count: size)
        try await withTransfer(server(bytes)) { client, _, dir in
            let target = dir.appendingPathComponent("target")
            for content in [bytes, Data(count: 10)] {
                try content.write(to: target)
                await expectError(.conflict(path: "target")) {
                    try await client.download(remotePath: "/a", to: target, options: options())
                }
                #expect(try Data(contentsOf: target) == content)
            }
            #expect(try localNames(dir) == ["target"])
        }
    }

    @Test func aCompletePartialIsPublishedWithItsAttributes() async throws {
        let bytes = patternData(count: size)
        let server = server(bytes)
        server.configure { $0.nodes["/a"]?.mode = 0o640 }
        try await withTransfer(server) { client, _, dir in
            let name = key().stagingName(for: Data("target".utf8))
            try bytes.write(to: dir.appendingPathComponent(String(decoding: name, as: UTF8.self)))
            try key().record().write(
                to: dir.appendingPathComponent(String(decoding: ResumeKey.recordName(for: name), as: UTF8.self))
            )
            let target = dir.appendingPathComponent("target")
            _ = try await client.download(remotePath: "/a", to: target, options: options(preserve: true))
            #expect(try Data(contentsOf: target) == bytes)
            #expect(try localMode(target) == 0o640 & ~(try localCreationMask(dir)))
            let values = try FileManager.default.attributesOfItem(atPath: target.path)
            #expect((values[.modificationDate] as? Date)?.timeIntervalSince1970 == Double(modified))
            #expect(try localNames(dir) == ["target"])
        }
    }

    private func writeLocal(_ dir: URL, _ bytes: Data) throws -> (URL, ResumeKey) {
        let url = dir.appendingPathComponent("source")
        try bytes.write(to: url)
        let directory = try LocalDirectory.open(path: dir.path)
        let info = try #require(try directory.stat(Data("source".utf8)))
        let key = ResumeKey(
            identity: "alice@host:22", path: Data("/up".utf8), size: UInt64(bytes.count),
            modified: clampedProtocolTime(info.modifiedAt), local: "\(info.id.device):\(info.id.inode)"
        )
        return (url, key)
    }

    private func failWrites(_ server: MemoryServer, after count: Int) {
        let writes = Counter()
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.write.rawValue, writes.increment() > count else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .failure)])
            }
        }
    }

    private func remotePartials(_ server: MemoryServer) -> [String] {
        server.nodes.keys.map(\.string).filter { $0.hasSuffix(".sftp-resume") }.sorted()
    }

    @Test func aCancelledPipelinedUploadResumesAtTheFirstGap() async throws {
        let bytes = patternData(count: size)
        let server = MemoryServer()
        let gap = UInt64(16 * 1024)
        let stop = UInt64(32 * 1024)
        server.configure {
            $0.intercept = { request, _ in
                guard request.type == SFTPPacketType.write.rawValue else { return .handle }
                var reader = SFTPReader(request.body)
                guard (try? reader.readStringBytes()) != nil, let offset = try? reader.readUInt64() else {
                    return .handle
                }
                return offset == gap || offset >= stop ? .hold : .handle
            }
        }
        try await withTransfer(server) { client, server, dir in
            let (local, _) = try writeLocal(dir, bytes)
            let upload = Task { try await client.upload(localURL: local, to: "/up", options: options()) }
            // All four pipeline slots must be held on the server: a write still
            // queued in the client when the task is cancelled fails with
            // CancellationError, and the upload rethrows whichever slot ends first.
            await server.waitUntil { server in
                let offsets = Set(server.writeRequests.filter { $0.path.string.hasSuffix(".sftp-resume") }.map(\.offset))
                return server.heldCount == 4 && offsets.contains(gap + 1024)
                    && (0..<16).allSatisfy { offsets.contains(UInt64($0 * 1024)) }
            }
            upload.cancel()
            await expectError(.cancelledAfterSend) { _ = try await upload.value }
            let partial = try #require(remotePartials(server).first)
            let staged = try #require(server.fileData(partial))
            #expect(staged.prefix(Int(gap)) == bytes.prefix(Int(gap)))
            #expect(staged[Int(gap)..<Int(gap + 1024)] == Data(count: 1024))
            #expect(staged[Int(gap + 1024)..<Int(gap + 2048)] == bytes[Int(gap + 1024)..<Int(gap + 2048)])
            server.configure { $0.intercept = nil }

            let outcome = try await client.upload(localURL: local, to: "/up", options: options())
            #expect(moved(outcome) == UInt64(size) - gap)
            #expect(server.fileData("/up") == bytes)
        }
    }

    @Test func anUploadContinuesAtTheEndOfItsVerifiedPartial() async throws {
        let bytes = patternData(count: size)
        let server = MemoryServer()
        failWrites(server, after: 61)
        try await withTransfer(server) { client, server, dir in
            let (local, _) = try writeLocal(dir, bytes)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: local.path)
            await expectServerStatus(.failure) {
                try await client.upload(localURL: local, to: "/up", options: options(depth: 1))
            }
            let partial = try #require(remotePartials(server).first)
            #expect(server.fileData(partial)?.count == 60 * 1024)
            #expect(server.remoteMode(partial) == 0o600)
            #expect(server.remoteMode(partial + ".meta") == 0o600)
            server.configure { $0.intercept = nil }
            let outcome = try await client.upload(localURL: local, to: "/up", options: options())
            #expect(server.fileData("/up") == bytes)
            #expect(server.remoteMode("/up") == 0o444)
            #expect(moved(outcome) == UInt64(size) - 60 * 1024)
            #expect(remotePartials(server).isEmpty)
            #expect(server.nodes.keys.map(\.string).filter { $0.hasSuffix(".meta") }.isEmpty)
        }
    }

    @Test func uploadResumeReadsTheWholeRecordAcrossShortReplies() async throws {
        let bytes = patternData(count: size)
        let server = MemoryServer()
        let identity = String(repeating: "x", count: 8 * 1024)
        try await withTransfer(server) { client, server, dir in
            let (local, original) = try writeLocal(dir, bytes)
            var key = original
            key.identity = identity
            let name = key.stagingName(for: Data("up".utf8))
            let partialPath = "/" + String(decoding: name, as: UTF8.self)
            let recordPath = "/" + String(decoding: ResumeKey.recordName(for: name), as: UTF8.self)
            let record = try key.record()
            #expect(record.count > 4096)
            server.configure {
                $0.maxReadChunk = 127
                $0.setFile(partialPath, bytes.prefix(40 * 1024), mode: 0o600)
                $0.setFile(recordPath, record, mode: 0o600)
            }
            let outcome = try await client.upload(localURL: local, to: "/up", options: options(identity: identity))
            #expect(moved(outcome) == UInt64(size) - 40 * 1024)
            #expect(server.fileData("/up") == bytes)
            #expect(server.entry(recordPath) == nil)
        }
    }

    @Test func refusedUploadPublicationLeavesThePartialPrivate() async throws {
        let bytes = patternData(count: 5000)
        let server = MemoryServer()
        server.configure {
            $0.creationMask = 0o200
            $0.intercept = { request, server in
                request.type == SFTPPacketType.rename.rawValue
                    ? .reply([server.statusPacket(request.id, .permissionDenied)]) : .handle
            }
        }
        try await withTransfer(server) { client, server, dir in
            let (local, _) = try writeLocal(dir, bytes)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: local.path)
            await expectServerStatus(.permissionDenied) {
                try await client.upload(localURL: local, to: "/up", options: options(preserve: true))
            }
            let partial = try #require(remotePartials(server).first)
            #expect(server.remoteMode(partial) == 0o600)
            #expect(server.remoteMode(partial + ".meta") == 0o600)
            server.configure { $0.intercept = nil }
            _ = try await client.upload(localURL: local, to: "/up", options: options(preserve: true))
            #expect(server.remoteMode("/up") == 0o444)
        }
    }

    @Test func refusedDownloadPublicationLeavesThePartialPrivate() async throws {
        let bytes = patternData(count: 5000)
        let server = server(bytes)
        server.configure {
            $0.nodes["/a"]?.mode = 0o444
            $0.intercept = { request, _ in readRequest(request) == nil ? .handle : .hold }
        }
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("target")
            let task = Task {
                try await client.download(remotePath: "/a", to: target, options: options(depth: 1))
            }
            await server.waitUntil { $0.heldCount == 1 }
            try Data("other".utf8).write(to: target)
            server.configure { $0.intercept = nil }
            server.releaseHeld()
            await expectError(.conflict(path: target.path)) { try await task.value }
            let partial = try #require(try partialFiles(dir).first)
            #expect(try localMode(dir.appendingPathComponent(partial)) == 0o600)
            #expect(try localMode(dir.appendingPathComponent(partial + ".meta")) == 0o600)
            try FileManager.default.removeItem(at: target)
            _ = try await client.download(remotePath: "/a", to: target, options: options())
            #expect(try localMode(target) == 0o444 & ~(try localCreationMask(dir)))
        }
    }

    @Test func anUploadPartialWhoseTailDiffersRestartsAtTheFirstMismatch() async throws {
        let bytes = patternData(count: size)
        let server = MemoryServer()
        failWrites(server, after: 61)
        try await withTransfer(server) { client, server, dir in
            let (local, _) = try writeLocal(dir, bytes)
            await expectServerStatus(.failure) {
                try await client.upload(localURL: local, to: "/up", options: options(depth: 1))
            }
            let partial = try #require(remotePartials(server).first)
            var damaged = try #require(server.fileData(partial))
            damaged[damaged.count - 10] ^= 0xFF
            server.configure { $0.setFile(partial, damaged) }
            server.configure { $0.intercept = nil }
            let outcome = try await client.upload(localURL: local, to: "/up", options: options())
            #expect(server.fileData("/up") == bytes)
            #expect(moved(outcome) == UInt64(size) - (60 * 1024 - 10))
        }
    }

    @Test func aRemoteFileAtTheStagingNameWithoutOurRecordIsLeftAlone() async throws {
        let bytes = patternData(count: 5000)
        let server = MemoryServer()
        try await withTransfer(server) { client, server, dir in
            let (local, key) = try writeLocal(dir, bytes)
            let name = "/" + String(decoding: key.stagingName(for: Data("up".utf8)), as: UTF8.self)
            server.configure { $0.setFile(name, Data("not ours".utf8)) }
            await expectError(.conflict(path: "/up")) {
                try await client.upload(localURL: local, to: "/up", options: options())
            }
            #expect(server.fileData(name) == Data("not ours".utf8))
            #expect(server.entry("/up") == nil)
        }
    }

    @Test func anUploadPartialOfAnotherIdentityIsNeitherUsedNorTouched() async throws {
        let bytes = patternData(count: size)
        let server = MemoryServer()
        failWrites(server, after: 61)
        try await withTransfer(server) { client, server, dir in
            let (local, _) = try writeLocal(dir, bytes)
            await expectServerStatus(.failure) {
                try await client.upload(localURL: local, to: "/up", options: options(depth: 1))
            }
            let before = remotePartials(server)
            let partial = try #require(before.first)
            let kept = server.fileData(partial)
            server.configure { $0.intercept = nil }
            let outcome = try await client.upload(localURL: local, to: "/up", options: options(identity: "bob@other:22"))
            #expect(moved(outcome) == UInt64(size))
            #expect(server.fileData(partial) == kept)
            #expect(server.fileData("/up") == bytes)
        }
    }

    @Test func anExistingRemoteTargetIsAConflictWhateverItsSize() async throws {
        let bytes = patternData(count: 5000)
        let server = MemoryServer()
        try await withTransfer(server) { client, server, dir in
            let (local, _) = try writeLocal(dir, bytes)
            for content in [bytes, Data(count: 10)] {
                server.configure { $0.setFile("/up", content) }
                await expectError(.conflict(path: "/up")) {
                    try await client.upload(localURL: local, to: "/up", options: options())
                }
                #expect(server.fileData("/up") == content)
            }
        }
    }

    @Test(arguments: [false, true])
    func aDropAfterRenameLeavesARecordThatRetryRemoves(useCleanupAPI: Bool) async throws {
        let bytes = patternData(count: 5000)
        let original = MemoryServer()
        original.configure {
            $0.intercept = { request, server in
                if request.type == SFTPPacketType.remove.rawValue,
                   request.firstPath?.string.hasSuffix(".sftp-resume.meta") == true,
                   server.fileData("/up") == bytes {
                    return .hold
                }
                return .handle
            }
        }
        try await withTransfer(original) { client, server, dir in
            let (local, key) = try writeLocal(dir, bytes)
            let upload = Task { try await client.upload(localURL: local, to: "/up", options: options()) }
            await server.waitUntil { $0.heldCount == 1 }
            server.disconnect()
            do {
                _ = try await upload.value
                Issue.record("The lost connection should reach the caller")
            } catch {
                #expect(isFatalTransferError(error))
            }
            let staging = key.stagingName(for: Data("up".utf8))
            let record = "/" + String(decoding: ResumeKey.recordName(for: staging), as: UTF8.self)
            #expect(server.fileData("/up") == bytes)
            let expected = try key.record()
            #expect(server.fileData(record) == expected)
            let reconnected = MemoryServer()
            reconnected.configure { $0.nodes = server.nodes }
            try await withMemoryClient(reconnected) { client, server in
                if useCleanupAPI {
                    let removed = try await client.removeStaleUploadResumeRecord(
                        localURL: local, to: "/up", resumeIdentity: key.identity)
                    #expect(removed)
                    let removedAgain = try await client.removeStaleUploadResumeRecord(
                        localURL: local, to: "/up", resumeIdentity: key.identity)
                    #expect(!removedAgain)
                } else {
                    await expectError(.conflict(path: "/up")) {
                        try await client.upload(localURL: local, to: "/up", options: options())
                    }
                }
                #expect(server.fileData("/up") == bytes)
                #expect(server.entry(record) == nil)
            }
        }
    }

    @Test func twoUploadsOfOnePartialInOneClientAreRefused() async throws {
        let bytes = patternData(count: size)
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, _ in request.type == SFTPPacketType.write.rawValue ? .hold : .handle }
        }
        try await withTransfer(server) { client, server, dir in
            let (local, _) = try writeLocal(dir, bytes)
            let first = Task { try await client.upload(localURL: local, to: "/up", options: options()) }
            await server.waitUntil { $0.heldCount > 0 }
            await expectError(.partialInUse(path: "/up")) {
                try await client.upload(localURL: local, to: "/up", options: options())
            }
            first.cancel()
            await expectError(.cancelledAfterSend) { _ = try await first.value }
        }
    }
}
