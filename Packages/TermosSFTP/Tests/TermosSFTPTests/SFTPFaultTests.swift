import Foundation
import Testing

@testable import TermosSFTP

@Suite struct SFTPFaultTests {
    @Test func reversedRepliesAssembleInOrder() async throws {
        let server = FakeSFTPServer()
        let bytes = patternData(count: 256 * 1024)
        server.updateBehavior {
            $0.content = bytes
            $0.reverseBatches = 4
        }
        try await withFakeClient(server: server) { client, dir in
            let target = dir.appendingPathComponent("out.bin")
            try await client.download(
                remotePath: "/remote.bin", to: target,
                options: SFTPTransferOptions(pipelineDepth: 16, chunkSize: 32 * 1024)
            )
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test func shortReadsAreReassembled() async throws {
        let server = FakeSFTPServer()
        let bytes = patternData(count: 100_000)
        server.updateBehavior {
            $0.content = bytes
            $0.maxReadChunk = 1000
        }
        try await withFakeClient(server: server) { client, dir in
            let target = dir.appendingPathComponent("out.bin")
            try await client.download(remotePath: "/remote.bin", to: target)
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test func wrongIDReplyIsIgnored() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior {
            $0.content = patternData(count: 10_000)
            $0.corruptNext = .wrongID
        }
        try await withFakeClient(server: server) { client, _ in
            let attributes = try await client.stat("/remote.bin")
            #expect(attributes.size == 10_000)
        }
    }

    @Test func unknownTypeFailsRequestAndKeepsConnection() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior {
            $0.content = patternData(count: 10)
            $0.corruptNext = .unknownType
        }
        try await withFakeClient(server: server) { client, _ in
            let error = await fault(of: { _ = try await client.stat("/remote.bin") })
            #expect(error == SFTPError.unexpectedResponse)
            let size = try await client.stat("/remote.bin").size
            #expect(size == 10)
        }
    }

    @Test func channelLossFailsEveryPendingRequest() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior { $0.hangAll = true }
        try await withTemporaryDirectory("loss") { dir in
            let channel = FakeSFTPChannel(server: server)
            let client = SFTPClient(channel: channel)
            try await client.start()
            defer { await client.close(); await channel.close() }
            let first = Task { _ = try await client.stat("/a") }
            let second = Task { _ = try await client.stat("/b") }
            let third = Task {
                _ = try await client.download(
                    remotePath: "/c", to: dir.appendingPathComponent("out.bin")
                )
            }
            try await Task.sleep(for: .milliseconds(100))
            channel.failReads(with: SFTPError.connectionLost)
            await expectError(SFTPError.connectionLost) { try await first.value }
            await expectError(SFTPError.connectionLost) { try await second.value }
            await expectError(SFTPError.connectionLost) { try await third.value }
            await expectError(SFTPError.connectionLost) { _ = try await client.stat("/d") }
        }
    }

    @Test func cancellationClosesHandleAndRemovesTemp() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior {
            $0.content = patternData(count: 10_000_000)
            $0.hangReads = true
        }
        try await withTemporaryDirectory("cancel") { dir in
            let channel = FakeSFTPChannel(server: server)
            let client = SFTPClient(channel: channel)
            try await client.start()
            defer { await client.close(); await channel.close() }
            let target = dir.appendingPathComponent("target.bin")
            let task = Task {
                try await client.download(remotePath: "/remote.bin", to: target)
            }
            var opened = false
            for _ in 0..<1000 {
                if server.snapshot().openCount >= 1 {
                    opened = true
                    break
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(opened)
            task.cancel()
            await expectCancellation { try await task.value }
            let state = server.snapshot()
            #expect(state.openHandles.isEmpty)
            #expect(state.closedHandles.count == 1)
            #expect(FileManager.default.fileExists(atPath: target.path) == false)
            #expect(
                FileManager.default.fileExists(
                    atPath: target.appendingPathExtension("sftp-part").path
                ) == false
            )
        }
    }

    @Test func resumeDownloadUsesPartialTemp() async throws {
        let server = FakeSFTPServer()
        let bytes = patternData(count: 200_000)
        server.updateBehavior { $0.content = bytes }
        try await withFakeClient(server: server) { client, dir in
            let target = dir.appendingPathComponent("target.bin")
            try bytes.prefix(80_000).write(to: target.appendingPathExtension("sftp-part"))
            try await client.download(
                remotePath: "/remote.bin", to: target,
                options: SFTPTransferOptions(resume: true)
            )
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test func resumeUploadStartsAtRemoteSize() async throws {
        let server = FakeSFTPServer()
        let bytes = patternData(count: 120_000)
        server.updateBehavior { $0.content = Data(bytes.prefix(50_000)) }
        try await withFakeClient(server: server) { client, dir in
            let local = dir.appendingPathComponent("source.bin")
            try bytes.write(to: local)
            try await client.upload(
                localURL: local, to: "/remote.bin",
                options: SFTPTransferOptions(resume: true)
            )
            let writes = server.snapshot().writes.sorted { $0.offset < $1.offset }
            #expect(writes.allSatisfy { $0.offset >= 50_000 })
            var covered = 50_000
            for write in writes {
                #expect(Int(write.offset) == covered)
                #expect(write.bytes == bytes[covered..<(covered + write.bytes.count)])
                covered += write.bytes.count
            }
            #expect(covered == 120_000)
        }
    }

    @Test func renameFallsBackWithoutPosixExtension() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior { $0.extensions = [:] }
        try await withFakeClient(server: server) { client, _ in
            try await client.rename("/old", to: "/new")
            let state = server.snapshot()
            #expect(state.sawClassicRename)
            #expect(state.sawPosixRename == false)
        }
    }

    @Test func renameUsesPosixExtensionWhenOffered() async throws {
        let server = FakeSFTPServer()
        try await withFakeClient(server: server) { client, _ in
            try await client.rename("/old", to: "/new")
            #expect(server.snapshot().sawPosixRename)
        }
    }

    @Test func missingExtensionsThrowTypedErrors() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior { $0.extensions = [:] }
        let channel = FakeSFTPChannel(server: server)
        let client = SFTPClient(channel: channel)
        try await client.start()
        defer { await client.close(); await channel.close() }
        await expectError(SFTPError.unsupportedExtension("statvfs@openssh.com")) {
            _ = try await client.statVFS(at: "/")
        }
        await expectError(SFTPError.unsupportedExtension("fsync@openssh.com")) {
            let handle = SFTPHandle(bytes: Data([0]))
            try await client.fsync(handle)
        }
    }

    @Test func statvfsDecodesFakeReply() async throws {
        let server = FakeSFTPServer()
        try await withFakeClient(server: server) { client, _ in
            let info = try await client.statVFS(at: "/")
            #expect(info.blockSize == 4096)
            #expect(info.maxNameLength == 255)
            #expect(server.snapshot().sawStatvfs)
        }
    }

    @Test func escapingNamesAreRejected() async throws {
        for name in ["../evil", "a/b", "", "a\0b"] {
            let server = FakeSFTPServer()
            server.updateBehavior { $0.directoryEntries = [name] }
            try await withFakeClient(server: server) { client, dir in
                do {
                    try await client.downloadDirectory(
                        remotePath: "/remote", to: dir.appendingPathComponent("out")
                    )
                    Issue.record("Expected pathEscapesBase for \(name)")
                } catch let error as SFTPError {
                    guard case .pathEscapesBase = error else {
                        Issue.record("Wrong error for \(name): \(error)")
                        return
                    }
                }
            }
        }
    }

    @Test func dotEntriesAreSkipped() async throws {
        for name in [".", ".."] {
            let server = FakeSFTPServer()
            server.updateBehavior { $0.directoryEntries = [name] }
            try await withFakeClient(server: server) { client, dir in
                let out = dir.appendingPathComponent("out")
                try await client.downloadDirectory(remotePath: "/remote", to: out)
                #expect(
                    try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty
                )
            }
        }
    }

    @Test func entryNameValidation() {
        #expect(throws: SFTPError.pathEscapesBase(path: "/d/../x")) {
            try validatedEntryName("../x", in: "/d")
        }
        #expect(throws: SFTPError.pathEscapesBase(path: "/d/a/b")) {
            try validatedEntryName("a/b", in: "/d")
        }
        #expect(throws: SFTPError.pathEscapesBase(path: "/d/")) {
            try validatedEntryName("", in: "/d")
        }
        #expect(throws: SFTPError.pathEscapesBase(path: "/d/.")) {
            try validatedEntryName(".", in: "/d")
        }
        #expect(throws: Never.self) {
            try validatedEntryName("ok name.txt", in: "/d")
        }
    }

    @Test func cancelledRequestLeavesOthersRunning() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior { $0.hangAll = true }
        let channel = FakeSFTPChannel(server: server)
        let client = SFTPClient(channel: channel)
        try await client.start()
        defer { await client.close(); await channel.close() }
        let first = Task { _ = try await client.stat("/a") }
        let second = Task { _ = try await client.stat("/b") }
        try await Task.sleep(for: .milliseconds(100))
        first.cancel()
        await expectCancellation { try await first.value }
        server.updateBehavior { $0.hangAll = false }
        #expect(try await client.stat("/c").size == 0)
        second.cancel()
        await expectCancellation { try await second.value }
    }

    private func fault(
        of body: @Sendable @escaping () async throws -> Void
    ) async -> SFTPError? {
        do {
            try await body()
            Issue.record("Expected an SFTPError")
            return nil
        } catch let error as SFTPError {
            return error
        } catch {
            Issue.record("Wrong error type: \(error)")
            return nil
        }
    }

    private func expectError(
        _ expected: SFTPError, of body: @Sendable @escaping () async throws -> Void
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

    private func expectCancellation(
        of body: @Sendable @escaping () async throws -> Void
    ) async {
        do {
            try await body()
            Issue.record("Expected cancellation")
        } catch is CancellationError {
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }
}

func withFakeClient(
    server: FakeSFTPServer,
    perform body: (SFTPClient, URL) async throws -> Void
) async throws {
    try await withTemporaryDirectory("fake") { dir in
        let channel = FakeSFTPChannel(server: server)
        let client = SFTPClient(channel: channel)
        try await client.start()
        do {
            try await body(client, dir)
        } catch {
            await client.close()
            await channel.close()
            throw error
        }
        await client.close()
        await channel.close()
    }
}
