import Foundation
import Testing

@testable import TermosSFTP

/// Tests against /usr/libexec/sftp-server, which serves the local file
/// system. The local and the remote side are the same directory tree.
@Suite(.timeLimit(.minutes(2))) struct SFTPRealServerTests {
    private func sparseFile(at url: URL, size: Int64) throws {
        let descriptor = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else {
            throw localFailure(url.path)
        }
        defer { close(descriptor) }
        guard ftruncate(descriptor, off_t(size)) == 0 else {
            throw localFailure(url.path)
        }
    }

    @Test func cancellingADownloadLeavesNoPartialFileAndAUsableClient() async throws {
        try await withSFTPClient { client, dir in
            let source = dir.appendingPathComponent("big.bin")
            try sparseFile(at: source, size: 2 * 1024 * 1024 * 1024)
            let target = dir.appendingPathComponent("out", isDirectory: true).appendingPathComponent("big.bin")
            let (stream, continuation) = SFTPClient.makeProgressStream()
            let task = Task { try await client.download(remotePath: source.path, to: target, progress: continuation) }
            for await update in stream where update.completedBytes > 0 {
                #expect(update.completedBytes < (update.totalBytes ?? .max), "the transfer ended before it was cancelled")
                break
            }
            task.cancel()
            await expectCancellation { _ = try await task.value }
            let leftovers = try localNames(target.deletingLastPathComponent())
            #expect(leftovers.isEmpty)
            let attributes = try await client.stat(source.path)
            #expect(attributes.size == 2 * 1024 * 1024 * 1024)
        }
    }

    @Test func cancellingAnUploadRemovesTheRemoteTemporary() async throws {
        try await withSFTPClient { client, dir in
            let source = dir.appendingPathComponent("big.bin")
            try sparseFile(at: source, size: 2 * 1024 * 1024 * 1024)
            let remoteDirectory = dir.appendingPathComponent("remote", isDirectory: true)
            try FileManager.default.createDirectory(at: remoteDirectory, withIntermediateDirectories: true)
            let (stream, continuation) = SFTPClient.makeProgressStream()
            let task = Task {
                try await client.upload(localURL: source, to: remoteDirectory.appendingPathComponent("big.bin").path, progress: continuation)
            }
            for await update in stream where update.completedBytes > 0 {
                #expect(update.completedBytes < (update.totalBytes ?? .max), "the transfer ended before it was cancelled")
                break
            }
            task.cancel()
            do {
                _ = try await task.value
                Issue.record("Expected the upload to be cancelled")
            } catch is CancellationError {
            } catch SFTPError.cancelledAfterSend {}
            let leftovers = try localNames(remoteDirectory)
            #expect(leftovers.isEmpty)
            let attributes = try await client.stat(source.path)
            #expect(attributes.size != nil)
        }
    }

    @Test func closingTheClientDuringATransferEndsItWithClosed() async throws {
        try await withSFTPClient { client, dir in
            let source = dir.appendingPathComponent("big.bin")
            try sparseFile(at: source, size: 2 * 1024 * 1024 * 1024)
            let target = dir.appendingPathComponent("out.bin")
            let (stream, continuation) = SFTPClient.makeProgressStream()
            let task = Task { try await client.download(remotePath: source.path, to: target, progress: continuation) }
            for await update in stream where update.completedBytes > 0 {
                #expect(update.completedBytes < (update.totalBytes ?? .max), "the transfer ended before it was cancelled")
                break
            }
            await client.close()
            do {
                _ = try await task.value
                Issue.record("Expected a failure")
            } catch let error as SFTPError {
                #expect(error == .closed)
            }
            let leftovers = try localNames(dir)
            #expect(leftovers == ["big.bin"])
        }
    }

    @Test func aTreeRoundTripsThroughTheRealServer() async throws {
        try await withSFTPClient { client, dir in
            let source = dir.appendingPathComponent("source", isDirectory: true)
            try FileManager.default.createDirectory(
                at: source.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true
            )
            try Data("one".utf8).write(to: source.appendingPathComponent("one.txt"))
            try Data("two".utf8).write(to: source.appendingPathComponent("sub/two.txt"))
            try FileManager.default.createSymbolicLink(
                atPath: source.appendingPathComponent("link").path, withDestinationPath: "one.txt"
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o640, .modificationDate: Date(timeIntervalSince1970: 1_500_000_000)],
                ofItemAtPath: source.appendingPathComponent("one.txt").path
            )
            let options = SFTPTransferOptions(preserveAttributes: true, symlinks: .recreate)
            let remote = dir.appendingPathComponent("tree").path
            let uploaded = try await client.uploadDirectory(localURL: source, to: remote, options: options)
            #expect(uploaded.isComplete)
            let names = Set(try await client.contentsOfDirectory(at: remote).map(\.filename))
            #expect(names == ["one.txt", "sub", "link"])
            let link = try await client.readlink(remote + "/link")
            #expect(link == "one.txt")

            let restored = dir.appendingPathComponent("restored", isDirectory: true)
            let downloaded = try await client.downloadDirectory(remotePath: remote, to: restored, options: options)
            #expect(downloaded.isComplete)
            #expect(downloaded.transferredFiles == 3)
            #expect(try Data(contentsOf: restored.appendingPathComponent("one.txt")) == Data("one".utf8))
            #expect(try Data(contentsOf: restored.appendingPathComponent("sub/two.txt")) == Data("two".utf8))
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: restored.appendingPathComponent("link").path)
            #expect(target == "one.txt")
            #expect(try localMode(restored.appendingPathComponent("one.txt")) == 0o640 & ~(try localCreationMask(dir)))
            let values = try FileManager.default.attributesOfItem(atPath: restored.appendingPathComponent("one.txt").path)
            #expect((values[.modificationDate] as? Date)?.timeIntervalSince1970 == 1_500_000_000)
        }
    }

    @Test func conflictPoliciesWorkAgainstTheRealServer() async throws {
        try await withSFTPClient { client, dir in
            let local = dir.appendingPathComponent("local.txt")
            try Data("new".utf8).write(to: local)
            let remote = dir.appendingPathComponent("remote.txt")
            try Data("old".utf8).write(to: remote)
            await expectError(.conflict(path: remote.path)) {
                try await client.upload(localURL: local, to: remote.path)
            }
            #expect(try Data(contentsOf: remote) == Data("old".utf8))
            let outcome = try await client.upload(
                localURL: local, to: remote.path, options: SFTPTransferOptions(conflict: .overwrite)
            )
            #expect(outcome == .transferred(bytes: 3, attributeError: nil))
            #expect(try Data(contentsOf: remote) == Data("new".utf8))
            let remaining = try localNames(dir).filter { $0.hasSuffix(".sftp-part") }
            #expect(remaining.isEmpty)
        }
    }

    @Test func removeTreeAndBigListingsWorkAgainstTheRealServer() async throws {
        try await withSFTPClient { client, dir in
            let big = dir.appendingPathComponent("big", isDirectory: true)
            try FileManager.default.createDirectory(at: big.appendingPathComponent("inner"), withIntermediateDirectories: true)
            for index in 0..<2000 {
                try Data().write(to: big.appendingPathComponent("file-\(index)"))
            }
            var count = 0
            for try await _ in client.directoryEntries(at: big.path) {
                count += 1
            }
            #expect(count == 2001)
            let summary = try await client.removeTree(big.path)
            #expect(summary.isComplete)
            #expect(summary.removedFiles == 2000)
            #expect(!FileManager.default.fileExists(atPath: big.path))
        }
    }

    @Test func limitsAndExpandPathAreAnsweredByTheRealServer() async throws {
        try await withSFTPClient { client, _ in
            let limits = try await client.limits()
            #expect(limits.maximumReadLength > 0)
            let home = try await client.expandPath("~")
            #expect(home.bytes.first == 0x2F)
        }
    }
}
