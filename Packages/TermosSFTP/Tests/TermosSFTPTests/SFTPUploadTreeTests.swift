import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPUploadTreeTests {
    private func makeTree(_ dir: URL) throws -> URL {
        let source = dir.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(
            at: source.appendingPathComponent("sub/deep", isDirectory: true), withIntermediateDirectories: true
        )
        try Data("alpha".utf8).write(to: source.appendingPathComponent("a.txt"))
        try Data("bravo".utf8).write(to: source.appendingPathComponent("sub/b.txt"))
        try Data("charlie".utf8).write(to: source.appendingPathComponent("sub/deep/c.txt"))
        return source
    }

    @Test func aTreeIsUploadedWithOneProgressStreamForTheWholeOperation() async throws {
        try await withTransfer { client, server, dir in
            let source = try makeTree(dir)
            let (stream, continuation) = AsyncStream<SFTPTransferProgress>.makeStream(bufferingPolicy: .unbounded)
            let summary = try await client.uploadDirectory(localURL: source, to: "/r/", progress: continuation)
            #expect(summary.isComplete)
            #expect(summary.transferredFiles == 3)
            #expect(summary.transferredBytes == 17)
            #expect(summary.createdDirectories == 3)
            #expect(server.fileData("/r/sub/deep/c.txt") == Data("charlie".utf8))
            #expect(server.fileData("/r/a.txt") == Data("alpha".utf8))
            var last: SFTPTransferProgress?
            var count = 0
            for await update in stream {
                last = update
                count += 1
            }
            #expect(last?.completedBytes == 17)
            #expect(last?.totalFiles == 3)
            #expect(last?.completedFiles == 3)
            #expect(last?.isTotalFinal == true)
            #expect(count > 3)
            #expect(server.openHandleCount == 0)
            #expect(remoteTemporaryNames(server).isEmpty)
        }
    }

    @Test func aFifoAndADeviceFailTheirEntriesWithoutBlocking() async throws {
        try await withTransfer { client, server, dir in
            let source = try makeTree(dir)
            #expect(mkfifo(source.appendingPathComponent("pipe").path, 0o600) == 0)
            try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("null").path, withDestinationPath: "/dev/null")
            let summary = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(symlinks: .follow)
            )
            #expect(Set(summary.failed.map(\.path)) == ["pipe", "null"])
            #expect(summary.failed.allSatisfy { if case .failed(.unsupportedFileType) = $0.result { true } else { false } })
            #expect(summary.transferredFiles == 3)
            #expect(server.entry("/r/pipe") == nil)
            #expect(server.entry("/r/null") == nil)
        }
    }

    @Test func followedLinksUploadWhatTheyPointAtAndLoopsAreRefused() async throws {
        try await withTransfer { client, server, dir in
            let source = try makeTree(dir)
            try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("filelink").path, withDestinationPath: "a.txt")
            try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("dirlink").path, withDestinationPath: "sub/deep")
            try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("sub/loop").path, withDestinationPath: "..")
            try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("dangling").path, withDestinationPath: "nowhere")
            let summary = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(symlinks: .follow)
            )
            #expect(server.fileData("/r/filelink") == Data("alpha".utf8))
            #expect(server.fileData("/r/dirlink/c.txt") == Data("charlie".utf8))
            let failures = Dictionary(uniqueKeysWithValues: summary.failed.map { ($0.path, $0.result) })
            #expect(failures["sub/loop"] == .failed(.symlinkLoop(path: "sub/loop")))
            #expect(failures.keys.contains("dangling"))
            #expect(summary.failed.count == 2)
            #expect(server.entry("/r/sub/loop") == nil)
        }
    }

    @Test func linksAreSkippedByDefaultAndRecreatedOnRequest() async throws {
        try await withTransfer { client, server, dir in
            let source = try makeTree(dir)
            try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "a.txt")
            let skipped = try await client.uploadDirectory(localURL: source, to: "/skip")
            #expect(skipped.skipped == [SFTPTransferEntry(path: "link", result: .skipped(.symbolicLink))])
            #expect(server.entry("/skip/link") == nil)
            let recreated = try await client.uploadDirectory(
                localURL: source, to: "/make", options: SFTPTransferOptions(symlinks: .recreate)
            )
            #expect(recreated.isComplete)
            let target = try await client.readlink("/make/link")
            #expect(target == "a.txt")
        }
    }

    @Test func refusedSymlinkCreationKeepsThePreviousRemoteFile() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/tree")
            $0.setFile("/tree/link", Data("old".utf8))
            $0.intercept = { request, server in
                request.type == SFTPPacketType.symlink.rawValue
                    ? .reply([server.statusPacket(request.id, .permissionDenied)]) : .handle
            }
        }
        try await withTransfer(server) { client, server, dir in
            try FileManager.default.createSymbolicLink(
                atPath: dir.appendingPathComponent("link").path, withDestinationPath: "target"
            )
            let summary = try await client.uploadDirectory(
                localURL: dir, to: "/tree", options: SFTPTransferOptions(conflict: .overwrite, symlinks: .recreate)
            )
            #expect(summary.failed.count == 1)
            #expect(server.fileData("/tree/link") == Data("old".utf8))
        }
    }

    @Test(arguments: [true, false])
    func failedSymlinkReplacementReportsTheBackup(_ loseBackupReply: Bool) async throws {
        let server = MemoryServer()
        let renames = Counter()
        let old = Data("old".utf8)
        server.configure {
            $0.extensions = [:]
            $0.setDirectory("/tree")
            $0.setFile("/tree/link", old)
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.rename.rawValue else { return .handle }
                if renames.increment() == 1 {
                    return loseBackupReply ? .handleWithoutReply : .handle
                }
                return .reply([server.statusPacket(request.id, .permissionDenied)])
            }
        }
        try await withTransfer(server, configuration: SFTPClientConfiguration(stallTimeout: .milliseconds(200))) {
            client, server, dir in
            try FileManager.default.createSymbolicLink(
                atPath: dir.appendingPathComponent("link").path, withDestinationPath: "target"
            )
            do {
                _ = try await client.uploadDirectory(
                    localURL: dir, to: "/tree",
                    options: SFTPTransferOptions(conflict: .overwrite, symlinks: .recreate, stopOnError: true)
                )
                Issue.record("Expected recovery to be required")
            } catch SFTPError.replacementRecoveryRequired(let backup) {
                #expect(server.fileData(backup.string) == old)
                #expect(server.entry("/tree/link") == nil)
                #expect(renames.value == (loseBackupReply ? 1 : 3))
            }
        }
    }

    @Test func aRemoteLinkWhereADirectoryIsExpectedIsNotFollowed() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/r")
            $0.setDirectory("/elsewhere")
            $0.setSymlink("/r/sub", target: "/elsewhere")
        }
        try await withTransfer(server) { client, server, dir in
            let source = try makeTree(dir)
            let summary = try await client.uploadDirectory(localURL: source, to: "/r")
            #expect(summary.failed.map(\.path) == ["sub"])
            #expect(summary.failed.first?.result == .failed(.typeMismatch(path: "/r/sub")))
            #expect(server.entry("/elsewhere/b.txt") == nil)
            #expect(server.entry("/elsewhere/deep") == nil)
            #expect(server.fileData("/r/a.txt") == Data("alpha".utf8))
        }
    }

    @Test func aRemoteLinkWhereAFileIsExpectedIsNotWrittenThrough() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/r")
            $0.setFile("/elsewhere", Data("keep".utf8))
            $0.setSymlink("/r/a.txt", target: "/elsewhere")
        }
        try await withTransfer(server) { client, server, dir in
            let source = try makeTree(dir)
            let summary = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(conflict: .overwrite)
            )
            #expect(summary.failed.map(\.path) == ["a.txt"])
            #expect(server.fileData("/elsewhere") == Data("keep".utf8))
            let opened = server.requestLog.filter { $0.type == SFTPPacketType.open.rawValue }.compactMap(\.firstPath)
            #expect(!opened.contains("/r/a.txt") && !opened.contains("/elsewhere"))
        }
    }

    @Test func aRemoteLinkIsFollowedOnlyWhenTheCallerChoseToFollowLinks() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/r")
            $0.setDirectory("/elsewhere")
            $0.setSymlink("/r/sub", target: "/elsewhere")
        }
        try await withTransfer(server) { client, server, dir in
            let source = try makeTree(dir)
            let summary = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(symlinks: .follow)
            )
            #expect(summary.isComplete, "\(summary.failed)")
            #expect(server.fileData("/elsewhere/b.txt") == Data("bravo".utf8))
        }
    }

    @Test func aDanglingRemoteLinkIsReplacedOnlyWhenAsked() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/r")
            $0.setSymlink("/r/link", target: "/nowhere")
        }
        try await withTransfer(server) { client, server, dir in
            let source = dir.appendingPathComponent("source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "a.txt")
            let failing = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(symlinks: .recreate)
            )
            #expect(failing.failed.first?.result == .failed(.conflict(path: "/r/link")))
            let replacing = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(conflict: .overwrite, symlinks: .recreate)
            )
            #expect(replacing.isComplete)
            let target = try await client.readlink("/r/link")
            #expect(target == "a.txt")
        }
    }

    @Test func anExistingRemoteDirectoryIsMergedWhateverStatusMkdirReturns() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/r")
            $0.setDirectory("/r/sub")
            $0.setFile("/r/own.txt", Data("mine".utf8))
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.mkdir.rawValue else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .permissionDenied)])
            }
        }
        try await withTransfer(server) { client, server, dir in
            let source = dir.appendingPathComponent("source")
            try FileManager.default.createDirectory(at: source.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try Data("b".utf8).write(to: source.appendingPathComponent("sub/b.txt"))
            let summary = try await client.uploadDirectory(localURL: source, to: "/r")
            #expect(summary.isComplete)
            #expect(summary.createdDirectories == 0)
            #expect(server.fileData("/r/sub/b.txt") == Data("b".utf8))
            #expect(server.fileData("/r/own.txt") == Data("mine".utf8))
        }
    }

    @Test func aFileWhereADirectoryShouldBeFailsThatEntryOnly() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/r")
            $0.setFile("/r/sub", Data("file".utf8))
        }
        try await withTransfer(server) { client, server, dir in
            let source = try makeTree(dir)
            let summary = try await client.uploadDirectory(localURL: source, to: "/r")
            #expect(summary.failed.first?.result == .failed(.typeMismatch(path: "/r/sub")))
            #expect(summary.transferredFiles == 1)
            #expect(server.fileData("/r/sub") == Data("file".utf8))
            await expectError(.typeMismatch(path: "/r/sub")) {
                _ = try await client.uploadDirectory(localURL: source, to: "/r/sub")
            }
        }
    }

    @Test func conflictPoliciesApplyToEachFile() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/r")
            $0.setFile("/r/a.txt", Data("old".utf8))
        }
        try await withTransfer(server) { client, server, dir in
            let source = try makeTree(dir)
            let failing = try await client.uploadDirectory(localURL: source, to: "/r")
            #expect(failing.failed == [SFTPTransferEntry(path: "a.txt", result: .failed(.conflict(path: "/r/a.txt")))])
            #expect(server.fileData("/r/a.txt") == Data("old".utf8))
            let skipping = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(conflict: .skip)
            )
            #expect(skipping.skipped.map(\.path).contains("a.txt"))
            #expect(skipping.transferredFiles == 0)
            let replacing = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(conflict: .overwrite)
            )
            #expect(replacing.transferredFiles == 3)
            #expect(server.fileData("/r/a.txt") == Data("alpha".utf8))
        }
    }

    @Test func attributesAreSetOncePerEntryAndAfterTheChildren() async throws {
        try await withTransfer { client, server, dir in
            let source = try makeTree(dir)
            let options = SFTPTransferOptions(preserveAttributes: true)
            let summary = try await client.uploadDirectory(localURL: source, to: "/r", options: options)
            #expect(summary.isComplete)
            let types = server.requestTypes
            #expect(types.filter { $0 == SFTPPacketType.fsetstat.rawValue }.count == 3)
            #expect(types.filter { $0 == SFTPPacketType.setstat.rawValue }.count == 3)
        }
    }

    @Test func anUnreadableDirectoryFailsItsEntryOnly() async throws {
        try await withTransfer { client, server, dir in
            let source = try makeTree(dir)
            let locked = source.appendingPathComponent("sub")
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
            let summary = try await client.uploadDirectory(localURL: source, to: "/r")
            #expect(summary.failed.map(\.path) == ["sub"])
            #expect(summary.transferredFiles == 1)
            #expect(server.fileData("/r/a.txt") == Data("alpha".utf8))
        }
    }

    @Test func theDepthLimitFailsTheDeepEntryOnly() async throws {
        try await withTransfer { client, server, dir in
            let source = try makeTree(dir)
            let summary = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(maximumDepth: 1)
            )
            #expect(summary.failed == [SFTPTransferEntry(path: "sub/deep", result: .failed(.directoryTooDeep(path: "sub/deep")))])
            #expect(server.fileData("/r/sub/b.txt") == Data("bravo".utf8))
        }
    }

    @Test func oneFailedFileDoesNotStopTheOthersUnlessAsked() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.open.rawValue, request.firstPath.map({ $0.string.contains("b.txt") }) == true else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .permissionDenied)])
            }
        }
        try await withTransfer(server) { client, server, dir in
            let source = try makeTree(dir)
            let summary = try await client.uploadDirectory(localURL: source, to: "/r")
            #expect(summary.transferredFiles == 2)
            #expect(summary.failed.map(\.path) == ["sub/b.txt"])
            await expectServerStatus(.permissionDenied) {
                _ = try await client.uploadDirectory(
                    localURL: source, to: "/s", options: SFTPTransferOptions(stopOnError: true)
                )
            }
            #expect(server.openHandleCount == 0)
            #expect(remoteTemporaryNames(server).isEmpty)
        }
    }

    @Test func cancellingClosesEveryHandleAndRemovesTemporaries() async throws {
        let server = MemoryServer()
        server.configure { $0.intercept = { request, _ in request.type == SFTPPacketType.write.rawValue ? .hold : .handle } }
        try await withTransfer(server) { client, server, dir in
            let source = try makeTree(dir)
            let task = Task { try await client.uploadDirectory(localURL: source, to: "/r") }
            await server.waitUntil { $0.heldCount > 0 }
            task.cancel()
            await expectError(.cancelledAfterSend) { _ = try await task.value }
            await server.waitUntil { $0.openHandleCount == 0 }
            #expect(remoteTemporaryNames(server).isEmpty)
        }
    }

    @Test func nameBytesSurviveTheTrip() async throws {
        try await withTransfer { client, server, dir in
            let source = dir.appendingPathComponent("source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let name = "cafe\u{301} \u{1F600}.txt"
            try Data("x".utf8).write(to: source.appendingPathComponent(name))
            let local = try LocalDirectory.open(path: source.path).nameReader().nextBatch(limit: 10) ?? []
            #expect(local.count == 1)
            _ = try await client.uploadDirectory(localURL: source, to: "/r")
            let uploaded = server.nodes.keys.first { $0.bytes.starts(with: Data("/r/".utf8)) && $0.bytes.count > 3 }
            #expect(uploaded?.bytes.dropFirst(3) == local[0])
        }
    }

    @Test func theRootsAreChecked() async throws {
        try await withTransfer { client, server, dir in
            let file = dir.appendingPathComponent("file")
            try Data("x".utf8).write(to: file)
            do {
                _ = try await client.uploadDirectory(localURL: file, to: "/r")
                Issue.record("Expected typeMismatch")
            } catch let error as SFTPError {
                guard case .typeMismatch = error else {
                    Issue.record("Wrong error: \(error)")
                    return
                }
            }
            #expect(server.entry("/r") == nil)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct SFTPUploadTreeStreamingTests {
    @Test func localEntriesAreUploadedBeforeTheDirectoryIsFullyRead() async throws {
        let server = MemoryServer()
        try await withTransfer(server) { client, server, dir in
            let source = dir.appendingPathComponent("source")
            for index in 0..<600 {
                try writeLocalFile(at: source.appendingPathComponent("f\(index)"), bytes: Data("x".utf8))
            }
            await expectError(.directoryTooLarge(path: source.path)) {
                try await client.uploadDirectory(
                    localURL: source, to: "/r", options: SFTPTransferOptions(maximumEntriesPerDirectory: 300)
                )
            }
            let uploaded = server.nodes.keys.filter { $0.parent == "/r" && $0 != "/r" }
            try #require(!uploaded.isEmpty)
            #expect(uploaded.count <= 300)
            #expect(uploaded.allSatisfy { server.fileData($0.string) == Data("x".utf8) })
        }
    }

    @Test func aLocalDirectoryOverTheEntryLimitFails() async throws {
        try await withTransfer { client, server, dir in
            let source = dir.appendingPathComponent("source")
            for index in 0..<30 {
                try writeLocalFile(at: source.appendingPathComponent("f\(index)"), bytes: Data("x".utf8))
            }
            do {
                _ = try await client.uploadDirectory(
                    localURL: source, to: "/r", options: SFTPTransferOptions(maximumEntriesPerDirectory: 20)
                )
                Issue.record("Expected directoryTooLarge")
            } catch let error as SFTPError {
                guard case .directoryTooLarge = error else {
                    Issue.record("Wrong error: \(error)")
                    return
                }
            }
        }
    }
}
