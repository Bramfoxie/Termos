import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPDownloadTreeTests {
    private func tree(_ server: MemoryServer) {
        server.configure {
            $0.setDirectory("/t")
            $0.setFile("/t/a.txt", Data("alpha".utf8))
            $0.setDirectory("/t/sub")
            $0.setFile("/t/sub/b.txt", Data("bravo".utf8))
            $0.setDirectory("/t/sub/deep")
            $0.setFile("/t/sub/deep/c.txt", Data("charlie".utf8))
        }
    }

    private func entry(_ name: String, _ permissions: UInt32, size: UInt64 = 0) -> MemoryServer.ListedEntry {
        MemoryServer.ListedEntry(
            name: SFTPPath(name),
            attributes: SFTPAttributes(size: size, permissions: permissions, accessedAt: 1_500_000_000, modifiedAt: 1_500_000_000)
        )
    }

    private func read(_ url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    @Test func aTreeIsRecreatedWithOneProgressStreamForTheWholeOperation() async throws {
        let server = MemoryServer()
        tree(server)
        try await withTransfer(server) { client, server, dir in
            let out = dir.appendingPathComponent("out")
            let (stream, continuation) = AsyncStream<SFTPTransferProgress>.makeStream(bufferingPolicy: .unbounded)
            let summary = try await client.downloadDirectory(remotePath: "/t/", to: out, progress: continuation)
            #expect(summary.isComplete)
            #expect(summary.transferredFiles == 3)
            #expect(summary.transferredBytes == 17)
            #expect(summary.createdDirectories == 2)
            #expect(try read(out.appendingPathComponent("sub/deep/c.txt")) == "charlie")
            #expect(try read(out.appendingPathComponent("a.txt")) == "alpha")
            var updates: [SFTPTransferProgress] = []
            for await update in stream {
                updates.append(update)
            }
            let last = try #require(updates.last)
            #expect(last.completedBytes == 17)
            #expect(last.totalBytes == 17)
            #expect(last.completedFiles == 3)
            #expect(last.totalFiles == 3)
            #expect(last.isTotalFinal)
            #expect(updates.contains { $0.completedFiles == 1 && $0.completedFiles < ($0.totalFiles ?? 0) })
            #expect(updates.map(\.completedBytes).isMonotonic)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aLinkThatPointsOutsideCannotBeWrittenThrough() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            $0.setDirectory("/t/a")
            $0.setFile("/t/a/pwned.txt", Data("pwned".utf8))
            $0.listingOverrides["/t"] = [
                MemoryServer.ListedEntry(
                    name: "a", attributes: SFTPAttributes(permissions: 0o120777)
                ),
                MemoryServer.ListedEntry(name: "a", attributes: SFTPAttributes(permissions: 0o040755)),
            ]
            $0.setSymlink("/t/a", target: "unused")
        }
        try await withTransfer(server) { client, server, dir in
            let outside = dir.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            server.configure { $0.setSymlink("/t/a", target: outside.path) }
            let out = dir.appendingPathComponent("out")
            let summary = try await client.downloadDirectory(
                remotePath: "/t", to: out, options: SFTPTransferOptions(symlinks: .recreate)
            )
            #expect(try localNames(outside) == [])
            #expect(summary.failed.map(\.path) == ["a"])
            #expect(summary.failed.first?.result == .failed(.nameCollision(path: "a")))
            let link = try FileManager.default.destinationOfSymbolicLink(atPath: out.appendingPathComponent("a").path)
            #expect(link == outside.path)
        }
    }

    private func aliases(_ dir: URL, _ first: String, _ second: String) throws -> Bool {
        let probe = dir.appendingPathComponent("alias-probe", isDirectory: true)
        try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: probe) }
        FileManager.default.createFile(atPath: probe.appendingPathComponent(first).path, contents: nil)
        return FileManager.default.fileExists(atPath: probe.appendingPathComponent(second).path)
    }

    @Test func namesThatTheVolumeMergesAreRefusedWhateverTheVolumeIs() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            $0.listingOverrides["/t"] = [
                entry("caf\u{E9}", 0o100644), entry("cafe\u{301}", 0o100644),
                entry("File", 0o100644), entry("file", 0o100644),
                entry("\u{3C3}", 0o100644), entry("\u{3C2}", 0o100644),
            ]
            for name in ["caf\u{E9}", "cafe\u{301}", "File", "file", "\u{3C3}", "\u{3C2}"] {
                $0.setFile("/t/" + name, Data())
            }
        }
        try await withTransfer(server) { client, _, dir in
            let merged = [("caf\u{E9}", "cafe\u{301}"), ("File", "file"), ("\u{3C3}", "\u{3C2}")]
                .filter { (try? aliases(dir, $0.0, $0.1)) == true }.count
            let out = dir.appendingPathComponent("out")
            let summary = try await client.downloadDirectory(remotePath: "/t", to: out)
            #expect(summary.failedCount == merged)
            #expect(summary.transferredFiles == 6 - merged)
            #expect(summary.failed.allSatisfy { if case .failed(.nameCollision) = $0.result { true } else { false } })
            #expect(try localNames(out).count == 6 - merged)
        }
    }

    @Test func directoriesThatTheVolumeMergesAreRefusedWhateverTheVolumeIs() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            $0.setDirectory("/t/\u{3C3}")
            $0.setFile("/t/\u{3C3}/one", Data("1".utf8))
            $0.setDirectory("/t/\u{3C2}")
            $0.setFile("/t/\u{3C2}/two", Data("2".utf8))
            $0.listingOverrides["/t"] = [entry("\u{3C3}", 0o040755), entry("\u{3C2}", 0o040755)]
        }
        try await withTransfer(server) { client, _, dir in
            let merged = try aliases(dir, "\u{3C3}", "\u{3C2}")
            let out = dir.appendingPathComponent("out")
            let summary = try await client.downloadDirectory(remotePath: "/t", to: out)
            #expect(summary.failedCount == (merged ? 1 : 0))
            #expect(try localNames(out).count == (merged ? 1 : 2))
        }
    }

    @Test func twoEntriesCannotMergeIntoTheSameExistingDirectory() async throws {
        try await withTransfer { client, server, dir in
            let first = "Folder"
            let second = try aliases(dir, first, "folder") ? "folder" : first
            server.configure {
                $0.setDirectory("/t")
                $0.setDirectory("/t/\(first)")
                $0.setDirectory("/t/\(second)")
                $0.setFile("/t/\(first)/one", Data("1".utf8))
                if second != first {
                    $0.setFile("/t/\(second)/two", Data("2".utf8))
                }
                $0.listingOverrides["/t"] = [entry(first, 0o040755), entry(second, 0o040755)]
            }
            let out = dir.appendingPathComponent("out")
            let existing = out.appendingPathComponent(first)
            try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
            let summary = try await client.downloadDirectory(remotePath: "/t", to: out)
            #expect(summary.createdDirectories == 0)
            #expect(summary.failed == [SFTPTransferEntry(path: second, result: .failed(.nameCollision(path: second)))])
            #expect(try localNames(existing) == ["one"])
        }
    }

    private func hardLinkInjection(_ conflict: SFTPConflictPolicy) async throws -> (SFTPTransferSummary, String) {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            $0.setFile("/t/first", Data("first".utf8))
            $0.setFile("/t/second", Data("second".utf8))
            $0.listingOverrides["/t"] = [entry("first", 0o100644, size: 5), entry("second", 0o100644, size: 6)]
        }
        var result: (SFTPTransferSummary, String)?
        try await withTransfer(server) { client, _, dir in
            let out = dir.appendingPathComponent("out")
            let first = out.appendingPathComponent("first").path
            let second = out.appendingPathComponent("second").path
            let summary = try await client.downloadDirectory(
                remotePath: "/t", to: out, options: SFTPTransferOptions(conflict: conflict),
                onEntry: { entry in
                    if entry.path == "first" {
                        _ = link(first, second)
                    }
                }
            )
            result = (summary, String(decoding: (try? Data(contentsOf: URL(fileURLWithPath: first))) ?? Data(), as: UTF8.self))
        }
        return try #require(result)
    }

    @Test(arguments: [SFTPConflictPolicy.fail, .skip, .overwrite])
    func aNameThatResolvesToAnEarlierFileOfTheRunIsACollision(_ conflict: SFTPConflictPolicy) async throws {
        let (summary, firstContents) = try await hardLinkInjection(conflict)
        #expect(summary.failedCount == 1)
        #expect(summary.failed.allSatisfy { if case .failed(.nameCollision) = $0.result { true } else { false } })
        #expect(firstContents == "first")
    }

    @Test func hostileNamesFailTheirEntryAndNothingElse() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            $0.setFile("/t/good", Data("good".utf8))
            $0.listingOverrides["/t"] = [
                entry("good", 0o100644, size: 4), entry("../evil", 0o100644), entry("a/b", 0o100644),
                entry("", 0o100644), entry("x\0y", 0o100644), entry(".", 0o040755), entry("..", 0o040755),
            ]
        }
        try await withTransfer(server) { client, server, dir in
            let out = dir.appendingPathComponent("out")
            let summary = try await client.downloadDirectory(remotePath: "/t", to: out)
            #expect(try localNames(out) == ["good"])
            #expect(try localNames(dir) == ["out"])
            #expect(summary.failed.count == 4)
            #expect(summary.failed.allSatisfy { if case .failed(.pathEscapesBase) = $0.result { true } else { false } })
            #expect(summary.transferredFiles == 1)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aRemoteLinkNeverReplacesALocalDirectory() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            $0.setSymlink("/t/docs", target: "/etc")
        }
        try await withTransfer(server) { client, _, dir in
            let out = dir.appendingPathComponent("out")
            let docs = out.appendingPathComponent("docs")
            try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
            try Data("thesis".utf8).write(to: docs.appendingPathComponent("thesis.txt"))
            for policy in [SFTPConflictPolicy.fail, .overwrite, .skip] {
                let summary = try await client.downloadDirectory(
                    remotePath: "/t", to: out, options: SFTPTransferOptions(conflict: policy, symlinks: .recreate)
                )
                #expect(summary.failed.first?.result == .failed(.typeMismatch(path: "docs")))
            }
            #expect(try read(docs.appendingPathComponent("thesis.txt")) == "thesis")
        }
    }

    @Test func existingDirectoriesMergeAndFilesFollowTheConflictPolicy() async throws {
        let server = MemoryServer()
        tree(server)
        try await withTransfer(server) { client, _, dir in
            let out = dir.appendingPathComponent("out")
            try FileManager.default.createDirectory(at: out.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try Data("mine".utf8).write(to: out.appendingPathComponent("a.txt"))
            try Data("keep".utf8).write(to: out.appendingPathComponent("sub/own.txt"))
            let failing = try await client.downloadDirectory(remotePath: "/t", to: out)
            #expect(failing.failed == [SFTPTransferEntry(path: "a.txt", result: .failed(.conflict(path: "a.txt")))])
            #expect(failing.transferredFiles == 2)
            #expect(try read(out.appendingPathComponent("a.txt")) == "mine")
            #expect(try read(out.appendingPathComponent("sub/own.txt")) == "keep")
            let skipping = try await client.downloadDirectory(
                remotePath: "/t", to: out, options: SFTPTransferOptions(conflict: .skip)
            )
            #expect(skipping.skipped.count == 3)
            #expect(skipping.transferredFiles == 0)
            #expect(skipping.isComplete)
            let replacing = try await client.downloadDirectory(
                remotePath: "/t", to: out, options: SFTPTransferOptions(conflict: .overwrite)
            )
            #expect(replacing.transferredFiles == 3)
            #expect(try read(out.appendingPathComponent("a.txt")) == "alpha")
        }
    }

    @Test func skippedFilesStillCompleteTheProgress() async throws {
        let server = MemoryServer()
        tree(server)
        try await withTransfer(server) { client, _, dir in
            let out = dir.appendingPathComponent("out")
            _ = try await client.downloadDirectory(remotePath: "/t", to: out)
            let (stream, continuation) = SFTPClient.makeProgressStream()
            _ = try await client.downloadDirectory(
                remotePath: "/t", to: out, options: SFTPTransferOptions(conflict: .skip), progress: continuation
            )
            var last: SFTPTransferProgress?
            for await update in stream {
                last = update
            }
            #expect(last?.completedBytes == 17)
            #expect(last?.completedFiles == 3)
        }
    }

    @Test func symlinksAreSkippedByDefaultAndReported() async throws {
        let server = MemoryServer()
        tree(server)
        server.configure { $0.setSymlink("/t/link", target: "a.txt") }
        try await withTransfer(server) { client, _, dir in
            let out = dir.appendingPathComponent("out")
            let summary = try await client.downloadDirectory(remotePath: "/t", to: out)
            #expect(summary.skipped == [SFTPTransferEntry(path: "link", result: .skipped(.symbolicLink))])
            #expect(try localNames(out) == ["a.txt", "sub"])
        }
    }

    @Test func symlinksAreRecreatedOnlyOnRequest() async throws {
        let server = MemoryServer()
        tree(server)
        server.configure { $0.setSymlink("/t/link", target: "a.txt") }
        try await withTransfer(server) { client, _, dir in
            let out = dir.appendingPathComponent("out")
            let summary = try await client.downloadDirectory(
                remotePath: "/t", to: out, options: SFTPTransferOptions(symlinks: .recreate)
            )
            #expect(summary.isComplete)
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: out.appendingPathComponent("link").path)
            #expect(target == "a.txt")
        }
    }

    @Test func followedLinksTransferWhatTheyPointAtAndLoopsAreRefused() async throws {
        let server = MemoryServer()
        tree(server)
        server.configure {
            $0.setSymlink("/t/filelink", target: "/t/a.txt")
            $0.setSymlink("/t/dirlink", target: "/t/sub/deep")
            $0.setSymlink("/t/sub/loop", target: "/t")
            $0.setSymlink("/t/dangling", target: "/nowhere")
        }
        try await withTransfer(server) { client, _, dir in
            let out = dir.appendingPathComponent("out")
            let summary = try await client.downloadDirectory(
                remotePath: "/t", to: out, options: SFTPTransferOptions(symlinks: .follow)
            )
            #expect(try read(out.appendingPathComponent("filelink")) == "alpha")
            #expect(try read(out.appendingPathComponent("dirlink/c.txt")) == "charlie")
            let failures = Dictionary(uniqueKeysWithValues: summary.failed.map { ($0.path, $0.result) })
            #expect(failures["sub/loop"] == .failed(.symlinkLoop(path: "sub/loop")))
            if case .failed(.serverStatus(let code, _))? = failures["dangling"] {
                #expect(code == .noSuchFile)
            } else {
                Issue.record("Expected a failure for the dangling link")
            }
            #expect(summary.failed.count == 2)
            #expect(!FileManager.default.fileExists(atPath: out.appendingPathComponent("sub/loop").path))
        }
    }

    @Test func specialFilesAreSkipped() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            $0.listingOverrides["/t"] = [entry("pipe", 0o010644), entry("sock", 0o140755), entry("tty", 0o020644)]
        }
        try await withTransfer(server) { client, _, dir in
            let out = dir.appendingPathComponent("out")
            let summary = try await client.downloadDirectory(remotePath: "/t", to: out)
            #expect(summary.skipped.map(\.path) == ["pipe", "sock", "tty"])
            #expect(summary.skipped.allSatisfy { $0.result == .skipped(.specialFile) })
            #expect(try localNames(out) == [])
        }
    }

    @Test func theDepthLimitFailsTheDeepEntryOnly() async throws {
        let server = MemoryServer()
        tree(server)
        try await withTransfer(server) { client, _, dir in
            let out = dir.appendingPathComponent("out")
            let summary = try await client.downloadDirectory(
                remotePath: "/t", to: out, options: SFTPTransferOptions(maximumDepth: 1)
            )
            #expect(summary.failed == [SFTPTransferEntry(path: "sub/deep", result: .failed(.directoryTooDeep(path: "sub/deep")))])
            #expect(try read(out.appendingPathComponent("sub/b.txt")) == "bravo")
        }
    }

    @Test func oneFailedFileDoesNotStopTheOthersUnlessAsked() async throws {
        let server = MemoryServer()
        tree(server)
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.open.rawValue, request.firstPath == "/t/sub/b.txt" else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .permissionDenied)])
            }
        }
        try await withTransfer(server) { client, server, dir in
            let out = dir.appendingPathComponent("out")
            let seen = Counter()
            let summary = try await client.downloadDirectory(
                remotePath: "/t", to: out, onEntry: { _ in seen.increment() }
            )
            #expect(summary.transferredFiles == 2)
            #expect(summary.failed.map(\.path) == ["sub/b.txt"])
            #expect(seen.value == 3)
            let stopping = dir.appendingPathComponent("stopping")
            await expectServerStatus(.permissionDenied) {
                _ = try await client.downloadDirectory(
                    remotePath: "/t", to: stopping, options: SFTPTransferOptions(stopOnError: true)
                )
            }
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func directoryHandlesAreClosedWhenAListingFails() async throws {
        let server = MemoryServer()
        tree(server)
        let listings = Counter()
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.readdir.rawValue, listings.increment() == 3 else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .permissionDenied)])
            }
        }
        try await withTransfer(server) { client, server, dir in
            let summary = try await client.downloadDirectory(remotePath: "/t", to: dir.appendingPathComponent("out"))
            #expect(!summary.failed.isEmpty)
            #expect(server.openDirectoryHandleCount == 0)
            #expect(server.openFileHandleCount == 0)
        }
    }

    @Test func cancellingClosesEveryHandleAndLeavesNoPartialFile() async throws {
        let server = MemoryServer()
        tree(server)
        server.configure { $0.intercept = { request, _ in readRequest(request) == nil ? .handle : .hold } }
        try await withTransfer(server) { client, server, dir in
            let out = dir.appendingPathComponent("out")
            let task = Task { try await client.downloadDirectory(remotePath: "/t", to: out) }
            await server.waitUntil { $0.heldCount > 0 }
            task.cancel()
            await expectCancellation { _ = try await task.value }
            #expect(server.openHandleCount == 0)
            let leftovers = try FileManager.default.subpathsOfDirectory(atPath: out.path).filter { $0.hasSuffix(".sftp-part") }
            #expect(leftovers.isEmpty)
        }
    }

    @Test func aNewTreeIsPrivateUntilItIsCompleteAndThenGetsTheRemoteModes() async throws {
        let server = MemoryServer()
        tree(server)
        server.configure {
            $0.setDirectory("/t", mode: 0o750)
            $0.setDirectory("/t/sub", mode: 0o755)
            $0.setFile("/t/a.txt", Data("alpha".utf8), mode: 0o640)
            $0.intercept = { request, _ in readRequest(request) == nil ? .handle : .hold }
        }
        try await withTransfer(server) { client, server, dir in
            let out = dir.appendingPathComponent("out")
            let task = Task { try await client.downloadDirectory(remotePath: "/t", to: out) }
            await server.waitUntil { $0.heldCount > 0 }
            #expect(try localMode(out) == 0o700)
            server.configure { $0.intercept = nil }
            server.releaseHeld()
            let summary = try await task.value
            #expect(summary.isComplete)
            let mask = try localCreationMask(dir)
            #expect(try localMode(out) == 0o750 & ~mask)
            #expect(try localMode(out.appendingPathComponent("sub")) == 0o755 & ~mask)
            #expect(try localMode(out.appendingPathComponent("a.txt")) == 0o640 & ~mask)
        }
    }

    @Test func directoryAttributesAreAppliedAfterTheChildren() async throws {
        let server = MemoryServer()
        tree(server)
        server.configure {
            $0.setDirectory("/t/sub", mode: 0o555)
            $0.nodes["/t/sub"]?.mtime = 1_400_000_000
        }
        try await withTransfer(server) { client, _, dir in
            let out = dir.appendingPathComponent("out")
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: out.appendingPathComponent("sub").path) }
            let summary = try await client.downloadDirectory(
                remotePath: "/t", to: out, options: SFTPTransferOptions(preserveAttributes: true)
            )
            #expect(summary.isComplete)
            let sub = out.appendingPathComponent("sub")
            #expect(try localMode(sub) == 0o555 & ~(try localCreationMask(dir)))
            let values = try FileManager.default.attributesOfItem(atPath: sub.path)
            #expect((values[.modificationDate] as? Date)?.timeIntervalSince1970 == 1_400_000_000)
        }
    }

    @Test func aNameThatIsNotUTF8FailsItsEntryWithATypedError() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            $0.setFile("/t/ok", Data("ok".utf8))
            $0.nodes[SFTPPath(bytes: Data("/t/caf".utf8) + Data([0xE9]))] = MemoryServer.Entry(kind: .file(Data("x".utf8)), mode: 0o644)
        }
        try await withTransfer(server) { client, server, dir in
            let probe = try LocalDirectory.open(path: dir.path)
            let volumeRefuses: Bool
            do {
                _ = try probe.openFile(Data("caf".utf8) + Data([0xE9]), flags: O_RDWR | O_CREAT | O_EXCL)
                volumeRefuses = false
            } catch SFTPError.localFailure(_, let code) {
                volumeRefuses = code == EILSEQ
            }
            let out = dir.appendingPathComponent("out")
            let summary = try await client.downloadDirectory(remotePath: "/t", to: out)
            if volumeRefuses {
                #expect(summary.transferredFiles == 1)
                #expect(summary.failed.count == 1)
                if case .failed(.localFailure(_, let code)) = summary.failed[0].result {
                    #expect(code == EILSEQ)
                } else {
                    Issue.record("Expected a local failure")
                }
            } else {
                #expect(summary.transferredFiles == 2)
                #expect(server.fileData("/t/caf") == nil)
            }
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func theRootsAreChecked() async throws {
        let server = MemoryServer()
        tree(server)
        try await withTransfer(server) { client, _, dir in
            await expectError(.typeMismatch(path: "/t/a.txt")) {
                _ = try await client.downloadDirectory(remotePath: "/t/a.txt", to: dir.appendingPathComponent("o"))
            }
            let blocker = dir.appendingPathComponent("blocker")
            try Data("x".utf8).write(to: blocker)
            do {
                _ = try await client.downloadDirectory(remotePath: "/t", to: blocker)
                Issue.record("Expected typeMismatch")
            } catch let error as SFTPError {
                guard case .typeMismatch = error else {
                    Issue.record("Wrong error: \(error)")
                    return
                }
            }
            #expect(try Data(contentsOf: blocker) == Data("x".utf8))
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct SFTPDownloadTreeStreamingTests {
    private func largeDirectory(_ count: Int, batch: Int) -> MemoryServer {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            for index in 0..<count {
                $0.setFile("/t/f\(String(format: "%04d", index))", Data("x".utf8))
            }
            $0.readdirBatch = batch
        }
        return server
    }

    @Test func entriesAreHandledBeforeTheListingEnds() async throws {
        let server = largeDirectory(40, batch: 10)
        let firstFile = Counter()
        server.configure {
            $0.intercept = { request, server in
                if request.type == SFTPPacketType.open.rawValue, firstFile.increment() == 1 {
                    firstFile.raise(to: 1000 + server.readdirs)
                }
                return .handle
            }
        }
        try await withTransfer(server) { client, server, dir in
            let summary = try await client.downloadDirectory(remotePath: "/t", to: dir.appendingPathComponent("out"))
            #expect(summary.transferredFiles == 40)
            #expect(firstFile.maximum == 1001)
        }
    }

    @Test func aDirectoryOverTheEntryLimitFailsInsteadOfGrowingWithoutBound() async throws {
        let server = largeDirectory(30, batch: 10)
        try await withTransfer(server) { client, server, dir in
            await expectError(.directoryTooLarge(path: "/t")) {
                _ = try await client.downloadDirectory(
                    remotePath: "/t", to: dir.appendingPathComponent("out"),
                    options: SFTPTransferOptions(maximumEntriesPerDirectory: 20)
                )
            }
            #expect(server.openHandleCount == 0)
        }
    }
}
