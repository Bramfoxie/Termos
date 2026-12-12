import Foundation
import Testing

@testable import TermosSFTP

@Suite struct SFTPClientTests {
    @Test func versionExchangeReportsExtensions() async throws {
        try await withSFTPClient { client, _ in
            #expect(await client.serverVersion == 3)
            let extensions = await client.serverExtensions
            #expect(extensions["posix-rename@openssh.com"] == "1")
            #expect(extensions["statvfs@openssh.com"] == "2")
            #expect(extensions["fsync@openssh.com"] == "1")
        }
    }

    @Test func startTwiceKeepsWorking() async throws {
        try await withSFTPClient { client, dir in
            try await client.start()
            let path = remoteChild(dir, "file.txt")
            try writeLocalFile(at: URL(fileURLWithPath: path), bytes: Data("hi".utf8))
            #expect(try await client.stat(path).size == 2)
        }
    }

    @Test func realpathResolvesDirectory() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "sub")
            try await client.makeDirectory(path)
            #expect(try await client.realpath(path).string == path)
        }
    }

    @Test func statReadsFileAttributes() async throws {
        try await withSFTPClient { client, dir in
            let url = dir.appendingPathComponent("file.bin")
            try writeLocalFile(at: url, bytes: Data(repeating: 7, count: 123))
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o640], ofItemAtPath: url.path
            )
            let attributes = try await client.stat(url.path)
            #expect(attributes.size == 123)
            #expect(attributes.isRegularFile)
            #expect(attributes.permissions.map { $0 & 0o7777 } == 0o640)
        }
    }

    @Test func lstatSeesLinkWhileStatFollows() async throws {
        try await withSFTPClient { client, dir in
            let target = remoteChild(dir, "target.txt")
            try writeLocalFile(at: URL(fileURLWithPath: target), bytes: Data("x".utf8))
            try FileManager.default.createSymbolicLink(
                atPath: remoteChild(dir, "link"), withDestinationPath: target
            )
            let linkAttributes = try await client.lstat(remoteChild(dir, "link"))
            #expect(linkAttributes.isSymbolicLink)
            let followed = try await client.stat(remoteChild(dir, "link"))
            #expect(followed.isRegularFile)
            #expect(followed.size == 1)
        }
    }

    @Test func fstatReadsOpenHandle() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "file.txt")
            try writeLocalFile(at: URL(fileURLWithPath: path), bytes: Data("hello".utf8))
            let handle = try await client.open(path, flags: [.read])
            let attributes = try await client.fstat(handle)
            try await client.closeHandle(handle)
            #expect(attributes.size == 5)
        }
    }

    @Test func setstatChangesModeAndTime() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "file.txt")
            try writeLocalFile(at: URL(fileURLWithPath: path), bytes: Data("hello".utf8))
            try await client.setStat(
                path,
                attributes: SFTPAttributes(
                    permissions: 0o100600, accessedAt: 1_700_000_000,
                    modifiedAt: 1_700_000_100
                )
            )
            let attributes = try await client.stat(path)
            #expect(attributes.permissions.map { $0 & 0o7777 } == 0o600)
            #expect(attributes.modifiedAt == 1_700_000_100)
            #expect(attributes.accessedAt == 1_700_000_000)
        }
    }

    @Test func fsetstatChangesOpenFile() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "file.txt")
            try writeLocalFile(at: URL(fileURLWithPath: path), bytes: Data("hello".utf8))
            let handle = try await client.open(path, flags: [.write])
            try await client.setStat(
                handle, attributes: SFTPAttributes(modifiedAt: 1_700_000_200)
            )
            try await client.closeHandle(handle)
            #expect(try await client.stat(path).modifiedAt == 1_700_000_200)
        }
    }

    @Test func readWriteRoundTrip() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "file.bin")
            let handle = try await client.open(path, flags: [.read, .write, .create])
            try await client.write(handle, offset: 0, data: Data("hello ".utf8))
            try await client.write(handle, offset: 6, data: Data("world".utf8))
            let first = try await client.read(handle, offset: 0, length: 5)
            let second = try await client.read(handle, offset: 6, length: 100)
            try await client.closeHandle(handle)
            #expect(first == Data("hello".utf8))
            #expect(second == Data("world".utf8))
            #expect(try await client.stat(path).size == 11)
        }
    }

    @Test func readPastEndReturnsEmpty() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "file.txt")
            try writeLocalFile(at: URL(fileURLWithPath: path), bytes: Data("hi".utf8))
            let handle = try await client.open(path, flags: [.read])
            let bytes = try await client.read(handle, offset: 100, length: 32)
            try await client.closeHandle(handle)
            #expect(bytes.isEmpty)
        }
    }

    @Test func directoryListingRoundTrip() async throws {
        try await withSFTPClient { client, dir in
            try writeLocalFile(
                at: dir.appendingPathComponent("a.txt"), bytes: Data("a".utf8)
            )
            try writeLocalFile(
                at: dir.appendingPathComponent("b.txt"), bytes: Data("bb".utf8)
            )
            try await client.makeDirectory(remoteChild(dir, "sub"))
            let entries = try await client.contentsOfDirectory(at: dir.path)
            let names = Set(entries.map(\.filename))
            #expect(names == ["a.txt", "b.txt", "sub"])
            let sizes = Dictionary(uniqueKeysWithValues: entries.map { ($0.filename, $0.attributes.size) })
            #expect(sizes["a.txt"] == 1)
            #expect(sizes["b.txt"] == 2)

            var count = 0
            var iterator = client.directoryEntries(at: dir.path).makeAsyncIterator()
            while let entry = try await iterator.next() {
                count += 1
                #expect(names.contains(entry.filename))
            }
            #expect(count == 3)
        }
    }

    @Test func earlyCloseLeavesDirectoryUsable() async throws {
        try await withSFTPClient { client, dir in
            try writeLocalFile(
                at: dir.appendingPathComponent("a.txt"), bytes: Data("a".utf8)
            )
            var iterator = client.directoryEntries(at: dir.path).makeAsyncIterator()
            _ = try await iterator.next()
            await iterator.close()
            #expect(try await client.contentsOfDirectory(at: dir.path).count == 1)
        }
    }

    @Test func removeMakesStatFail() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "file.txt")
            try writeLocalFile(at: URL(fileURLWithPath: path), bytes: Data("hi".utf8))
            try await client.remove(path)
            await expectStatus(.noSuchFile) { _ = try await client.stat(path) }
        }
    }

    @Test func removingMissingFileReportsNoSuchFile() async throws {
        try await withSFTPClient { client, dir in
            await expectStatus(.noSuchFile) {
                try await client.remove(remoteChild(dir, "missing"))
            }
        }
    }

    @Test func mkdirAndRmdirRoundTrip() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "newdir")
            try await client.makeDirectory(path)
            #expect(try await client.stat(path).isDirectory)
            try await client.removeDirectory(path)
            await expectStatus(.noSuchFile) { _ = try await client.stat(path) }
        }
    }

    @Test func rmdirRefusesNonEmptyDirectory() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "full")
            try await client.makeDirectory(path)
            try writeLocalFile(
                at: URL(fileURLWithPath: remoteChild(URL(fileURLWithPath: path), "f")),
                bytes: Data("x".utf8)
            )
            let error = await failure(of: { try await client.removeDirectory(path) })
            #expect(error?.code == SFTPError.serverStatus(code: .failure, message: "").code)
        }
    }

    @Test func renameReplacesExistingTarget() async throws {
        try await withSFTPClient { client, dir in
            let source = remoteChild(dir, "old.txt")
            let target = remoteChild(dir, "new.txt")
            try writeLocalFile(at: URL(fileURLWithPath: source), bytes: Data("new".utf8))
            try writeLocalFile(at: URL(fileURLWithPath: target), bytes: Data("old".utf8))
            try await client.rename(source, to: target)
            await expectStatus(.noSuchFile) { _ = try await client.stat(source) }
            let handle = try await client.open(target, flags: [.read])
            let bytes = try await client.read(handle, offset: 0, length: 16)
            try await client.closeHandle(handle)
            #expect(bytes == Data("new".utf8))
        }
    }

    @Test func symlinkAndReadlinkRoundTrip() async throws {
        try await withSFTPClient { client, dir in
            let target = remoteChild(dir, "target.txt")
            try writeLocalFile(at: URL(fileURLWithPath: target), bytes: Data("x".utf8))
            let link = remoteChild(dir, "link")
            try await client.symlink(at: link, to: target)
            #expect(try await client.readlink(link).string == target)
            #expect(try await client.lstat(link).isSymbolicLink)
        }
    }

    @Test func statvfsReportsFilesystem() async throws {
        try await withSFTPClient { client, dir in
            let info = try await client.statVFS(at: dir.path)
            #expect(info.blockSize > 0)
            #expect(info.blocks > 0)
            #expect(info.maxNameLength > 0)
        }
    }

    @Test func fsyncFlushesOpenFile() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "file.txt")
            let handle = try await client.open(path, flags: [.read, .write, .create])
            try await client.write(handle, offset: 0, data: Data("data".utf8))
            try await client.fsync(handle)
            try await client.closeHandle(handle)
            #expect(try await client.stat(path).size == 4)
        }
    }

    @Test func concurrentRequestsAllSucceed() async throws {
        try await withSFTPClient { client, dir in
            let path = remoteChild(dir, "file.txt")
            try writeLocalFile(
                at: URL(fileURLWithPath: path), bytes: Data(repeating: 3, count: 999)
            )
            let sizes = try await withThrowingTaskGroup(of: UInt64?.self) { group in
                for _ in 0..<32 {
                    group.addTask { try await client.stat(path).size }
                }
                var collected: [UInt64?] = []
                for try await size in group {
                    collected.append(size)
                }
                return collected
            }
            #expect(sizes.count == 32)
            #expect(sizes.allSatisfy { $0 == 999 })
        }
    }

    @Test func serverStatusComparesByValue() async throws {
        try await withSFTPClient { client, dir in
            let error = await failure(of: { _ = try await client.stat(remoteChild(dir, "missing")) })
            let message = try #require(error?.serverMessage)
            #expect(!message.isEmpty)
            #expect(error == SFTPError.serverStatus(code: .noSuchFile, message: message))
            #expect(error != SFTPError.serverStatus(code: .permissionDenied, message: message))
            #expect(error != SFTPError.serverStatus(code: .noSuchFile, message: message + "x"))
            #expect(error != SFTPError.connectionLost)
        }
    }

    private func failure(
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

    private func expectStatus(
        _ status: SFTPStatus, of body: @Sendable @escaping () async throws -> Void
    ) async {
        do {
            try await body()
            Issue.record("Expected status \(status)")
        } catch let error as SFTPError {
            guard case .serverStatus(let code, _) = error, code == status else {
                Issue.record("Wrong error: \(error)")
                return
            }
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }
}
