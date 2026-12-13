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
            let leftovers = try localNames(dir).filter { $0.hasSuffix(".sftp-part") }
            #expect(leftovers.isEmpty)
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
            let leftovers = try localNames(dir).filter { $0.hasPrefix("target") || $0.hasSuffix(".sftp-part") }
            #expect(leftovers.isEmpty)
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
            let attributes = try await client.stat(remote)
            let key = ResumeKey(
                identity: "test@local", path: Data(remote.utf8), size: 200_000, modified: attributes.modifiedAt ?? 0
            )
            let partial = key.stagingName(for: Data("target.bin".utf8))
            try bytes.prefix(80_000).write(
                to: dir.appendingPathComponent(String(decoding: partial, as: UTF8.self))
            )
            try key.record().write(
                to: dir.appendingPathComponent(String(decoding: ResumeKey.recordName(for: partial), as: UTF8.self))
            )
            try await client.download(
                remotePath: remote, to: target,
                options: SFTPTransferOptions(conflict: .resume, resumeIdentity: "test@local")
            )
            #expect(try Data(contentsOf: target) == bytes)
            let leftovers = try localNames(dir).filter { $0.hasSuffix(".sftp-part") || $0.hasSuffix(".sftp-resume") || $0.hasSuffix(".meta") }
            #expect(leftovers.isEmpty)
        }
    }

    @Test func resumeUploadContinuesFromRemoteSize() async throws {
        try await withSFTPClient { client, dir in
            let bytes = patternData(count: 120_000)
            let local = dir.appendingPathComponent("source.bin")
            try bytes.write(to: local)
            let remote = remoteChild(dir, "remote.bin")
            let info = try #require(try LocalDirectory.open(path: dir.path).stat(Data("source.bin".utf8)))
            let key = ResumeKey(
                identity: "test@local", path: Data(remote.utf8), size: 120_000,
                modified: clampedProtocolTime(info.modifiedAt), local: "\(info.id.device):\(info.id.inode)"
            )
            let partial = key.stagingName(for: Data("remote.bin".utf8))
            let staging = SFTPPath(remote).parent.appending(SFTPPath(bytes: partial))
            let record = SFTPPath(remote).parent.appending(SFTPPath(bytes: ResumeKey.recordName(for: partial)))
            for (path, content) in [(staging, Data(bytes.prefix(50_000))), (record, try key.record())] {
                let handle = try await client.open(path, flags: [.write, .create])
                try await client.write(handle, offset: 0, data: content)
                try await client.closeHandle(handle)
            }
            try await client.upload(
                localURL: local, to: remote,
                options: SFTPTransferOptions(conflict: .resume, resumeIdentity: "test@local")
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
