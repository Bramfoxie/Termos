import Foundation
import Testing

@testable import TermosSFTP

@Suite struct SFTPTransferTests {
    @Test func downloadUploadRoundTrip() async throws {
        try await withSFTPClient { client, dir in
            let bytes = patternData(count: 300_000)
            let local = dir.appendingPathComponent("source.bin")
            try bytes.write(to: local)
            let remote = remoteChild(dir, "remote.bin")
            let back = dir.appendingPathComponent("back.bin")

            var uploadProgress: [SFTPTransferProgress] = []
            let (uploadStream, uploadContinuation) = SFTPClient.makeProgressStream()
            try await client.upload(localURL: local, to: remote, progress: uploadContinuation)
            for await update in uploadStream {
                uploadProgress.append(update)
            }
            #expect(uploadProgress.last?.completedBytes == 300_000)
            #expect(uploadProgress.last?.totalBytes == 300_000)
            #expect(uploadProgress.map(\.completedBytes).isMonotonic)

            var downloadProgress: [SFTPTransferProgress] = []
            let (downloadStream, downloadContinuation) = SFTPClient.makeProgressStream()
            try await client.download(
                remotePath: remote, to: back, progress: downloadContinuation
            )
            for await update in downloadStream {
                downloadProgress.append(update)
            }
            #expect(downloadProgress.last?.completedBytes == 300_000)
            #expect(try Data(contentsOf: back) == bytes)
            #expect(remoteFileExists(dir, "remote.bin.sftp-part") == false)
        }
    }

    @Test func missingRemoteRemovesTemporaryFile() async throws {
        try await withSFTPClient { client, dir in
            let target = dir.appendingPathComponent("target.bin")
            await expectStatus(.noSuchFile) {
                try await client.download(
                    remotePath: remoteChild(dir, "missing.bin"), to: target
                )
            }
            #expect(remoteFileExists(dir, "target.bin.sftp-part") == false)
            #expect(remoteFileExists(dir, "target.bin") == false)
        }
    }

    @Test func resumeDownloadCompletesPartialFile() async throws {
        try await withSFTPClient { client, dir in
            let bytes = patternData(count: 200_000)
            let remote = remoteChild(dir, "remote.bin")
            try bytes.write(to: dir.appendingPathComponent("source.bin"))
            try await client.upload(
                localURL: dir.appendingPathComponent("source.bin"), to: remote
            )
            let target = dir.appendingPathComponent("target.bin")
            let partial = target.appendingPathExtension("sftp-part")
            try bytes.prefix(80_000).write(to: partial)
            try await client.download(
                remotePath: remote, to: target, options: SFTPTransferOptions(resume: true)
            )
            #expect(try Data(contentsOf: target) == bytes)
            #expect(remoteFileExists(dir, "target.bin.sftp-part") == false)
        }
    }

    @Test func resumeUploadContinuesFromRemoteSize() async throws {
        try await withSFTPClient { client, dir in
            let bytes = patternData(count: 120_000)
            let local = dir.appendingPathComponent("source.bin")
            try bytes.write(to: local)
            let remote = remoteChild(dir, "remote.bin")
            let handle = try await client.open(remote, flags: [.write, .create])
            try await client.write(handle, offset: 0, data: bytes.prefix(50_000))
            try await client.closeHandle(handle)
            try await client.upload(
                localURL: local, to: remote, options: SFTPTransferOptions(resume: true)
            )
            #expect(try await client.stat(remote).size == 120_000)
            let check = try await client.open(remote, flags: [.read])
            let roundTrip = try await client.read(check, offset: 0, length: 120_000)
            try await client.closeHandle(check)
            #expect(roundTrip == bytes)
        }
    }

    @Test func preserveAttributesRoundTrip() async throws {
        try await withSFTPClient { client, dir in
            let local = dir.appendingPathComponent("source.bin")
            try patternData(count: 1000).write(to: local)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o640, .modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                ofItemAtPath: local.path
            )
            let remote = remoteChild(dir, "remote.bin")
            try await client.upload(
                localURL: local, to: remote,
                options: SFTPTransferOptions(preserveAttributes: true)
            )
            let remoteAttributes = try await client.stat(remote)
            #expect(remoteAttributes.permissions.map { $0 & 0o7777 } == 0o640)
            #expect(remoteAttributes.modifiedAt == 1_600_000_000)
            let back = dir.appendingPathComponent("back.bin")
            try await client.download(
                remotePath: remote, to: back,
                options: SFTPTransferOptions(preserveAttributes: true)
            )
            let values = try FileManager.default.attributesOfItem(atPath: back.path)
            let permissions = (values[.posixPermissions] as? NSNumber)?.uint32Value
            #expect(permissions.map { $0 & 0o7777 } == 0o640)
            #expect((values[.modificationDate] as? Date)?.timeIntervalSince1970 == 1_600_000_000)
        }
    }

    @Test func recursiveRoundTripRecreatesTree() async throws {
        try await withSFTPClient { client, dir in
            let source = dir.appendingPathComponent("source", isDirectory: true)
            try FileManager.default.createDirectory(
                at: source.appendingPathComponent("sub", isDirectory: true),
                withIntermediateDirectories: true
            )
            try Data("one".utf8).write(to: source.appendingPathComponent("one.txt"))
            try Data("two".utf8).write(to: source.appendingPathComponent("sub/two.txt"))
            try FileManager.default.createSymbolicLink(
                atPath: source.appendingPathComponent("link").path,
                withDestinationPath: "one.txt"
            )
            let options = SFTPTransferOptions(preserveAttributes: true)
            let remote = remoteChild(dir, "tree")
            try await client.uploadDirectory(localURL: source, to: remote, options: options)
            let names = Set(try await client.contentsOfDirectory(at: remote).map(\.filename))
            #expect(names == ["one.txt", "sub", "link"])
            #expect(try await client.readlink(remoteChild(URL(fileURLWithPath: remote), "link")).string == "one.txt")

            let restored = dir.appendingPathComponent("restored", isDirectory: true)
            try await client.downloadDirectory(remotePath: remote, to: restored, options: options)
            #expect(try Data(contentsOf: restored.appendingPathComponent("one.txt")) == Data("one".utf8))
            #expect(
                try Data(contentsOf: restored.appendingPathComponent("sub/two.txt")) == Data("two".utf8)
            )
            #expect(
                try FileManager.default.destinationOfSymbolicLink(
                    atPath: restored.appendingPathComponent("link").path
                ) == "one.txt"
            )
        }
    }

    @Test func uploadDirectoryRefusesBlockedRemote() async throws {
        try await withSFTPClient { client, dir in
            let blocker = remoteChild(dir, "blocker")
            try Data("x".utf8).write(to: URL(fileURLWithPath: blocker))
            let source = dir.appendingPathComponent("source", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            do {
                try await client.uploadDirectory(localURL: source, to: blocker)
                Issue.record("Expected typeMismatch")
            } catch let error as SFTPError {
                #expect(error == SFTPError.typeMismatch(path: blocker))
            }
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

func patternData(count: Int) -> Data {
    Data((0..<count).map { UInt8(($0 &* 7 &+ 13) % 256) })
}

func remoteFileExists(_ dir: URL, _ name: String) -> Bool {
    FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
}

extension Array where Element == UInt64 {
    var isMonotonic: Bool {
        zip(self, dropFirst()).allSatisfy { $0 <= $1 }
    }
}
