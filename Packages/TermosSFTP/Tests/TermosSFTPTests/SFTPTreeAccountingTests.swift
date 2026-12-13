import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPTreeAccountingTests {
    private func makeTree(_ dir: URL) throws -> URL {
        let source = dir.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(
            at: source.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true
        )
        try Data("alpha".utf8).write(to: source.appendingPathComponent("a.txt"))
        try Data("bravo".utf8).write(to: source.appendingPathComponent("sub/b.txt"))
        return source
    }

    private func lastProgress(
        _ stream: AsyncStream<SFTPTransferProgress>
    ) async -> (last: SFTPTransferProgress?, overran: Bool) {
        var last: SFTPTransferProgress?
        var overran = false
        for await update in stream {
            last = update
            if update.completedBytes > update.totalBytes ?? 0 || update.completedFiles > update.totalFiles ?? 0 {
                overran = true
            }
        }
        return (last, overran)
    }

    @Test func refusedAttributesOfATreeAreReportedAsWarnings() async throws {
        let server = MemoryServer()
        server.configure {
            $0.intercept = { request, server in
                let refused = [SFTPPacketType.setstat.rawValue, SFTPPacketType.fsetstat.rawValue]
                return refused.contains(request.type)
                    ? .reply([server.statusPacket(request.id, .permissionDenied)]) : .handle
            }
        }
        try await withTransfer(server) { client, _, dir in
            let source = try makeTree(dir)
            let summary = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(preserveAttributes: true)
            )
            #expect(summary.isComplete)
            #expect(summary.transferredFiles == 2)
            #expect(Set(summary.warnings.map(\.path)) == ["a.txt", "sub/b.txt", "sub", "."])
            #expect(summary.warningCount == 4)
            #expect(summary.warnings.allSatisfy {
                if case .serverStatus(.permissionDenied, _) = $0.error { true } else { false }
            })
        }
    }

    @Test func aRecreatedLinkIsCountedLikeAFile() async throws {
        try await withTransfer { client, _, dir in
            let source = try makeTree(dir)
            try FileManager.default.createSymbolicLink(
                atPath: source.appendingPathComponent("link").path, withDestinationPath: "a.txt"
            )
            let (stream, continuation) = AsyncStream<SFTPTransferProgress>.makeStream(bufferingPolicy: .unbounded)
            let summary = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(symlinks: .recreate), progress: continuation
            )
            let progress = await lastProgress(stream)
            #expect(summary.transferredFiles == 3)
            #expect(progress.last?.totalFiles == 3)
            #expect(progress.last?.completedFiles == 3)
            #expect(!progress.overran)
        }
    }

    @Test func followedLinksCountTowardTheTotals() async throws {
        try await withTransfer { client, _, dir in
            let source = try makeTree(dir)
            try FileManager.default.createSymbolicLink(
                atPath: source.appendingPathComponent("link").path, withDestinationPath: "a.txt"
            )
            let (stream, continuation) = AsyncStream<SFTPTransferProgress>.makeStream(bufferingPolicy: .unbounded)
            let summary = try await client.uploadDirectory(
                localURL: source, to: "/r", options: SFTPTransferOptions(symlinks: .follow), progress: continuation
            )
            let progress = await lastProgress(stream)
            #expect(summary.isComplete)
            #expect(progress.last?.totalBytes == 15)
            #expect(progress.last?.completedBytes == 15)
            #expect(progress.last?.totalFiles == 3)
            #expect(!progress.overran)
        }
    }

    @Test func aDownloadedLinkIsCountedAndFollowedLinksAddToTheTotals() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/t")
            $0.setFile("/t/a.txt", Data("alpha".utf8))
            $0.setSymlink("/t/link", target: "a.txt")
        }
        try await withTransfer(server) { client, _, dir in
            for (policy, files, bytes) in [(SFTPSymlinkPolicy.recreate, 2, 5), (.follow, 2, 10)] {
                let (stream, continuation) = AsyncStream<SFTPTransferProgress>.makeStream(bufferingPolicy: .unbounded)
                let out = dir.appendingPathComponent("out-\(files)-\(bytes)")
                let summary = try await client.downloadDirectory(
                    remotePath: "/t", to: out, options: SFTPTransferOptions(symlinks: policy), progress: continuation
                )
                let progress = await lastProgress(stream)
                #expect(summary.isComplete)
                #expect(progress.last?.totalFiles == files)
                #expect(progress.last?.completedFiles == files)
                #expect(progress.last?.totalBytes == UInt64(bytes))
                #expect(!progress.overran)
            }
        }
    }

    @Test func progressNeverRunsPastItsTotals() async {
        let (stream, continuation) = AsyncStream<SFTPTransferProgress>.makeStream(bufferingPolicy: .unbounded)
        let tracker = TransferTracker(progress: continuation, isTreeTransfer: true)
        tracker.discover(bytes: 10, files: 1)
        tracker.advance(bytes: 25)
        tracker.fileFinished()
        tracker.fileFinished()
        tracker.finish()
        var last: SFTPTransferProgress?
        for await update in stream {
            last = update
        }
        #expect(last?.completedBytes == 25)
        #expect((last?.totalBytes ?? 0) >= 25)
        #expect((last?.totalFiles ?? 0) >= 2)
    }

    @Test func aBrokenConnectionIsNotReportedAsTheEarlierMkdirFailure() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setDirectory("/r")
            $0.intercept = { request, server in
                switch request.type {
                case SFTPPacketType.mkdir.rawValue:
                    return .reply([server.statusPacket(request.id, .failure)])
                case SFTPPacketType.lstat.rawValue:
                    return .hold
                default:
                    return .handle
                }
            }
        }
        try await withTransfer(server) { client, server, dir in
            let source = try makeTree(dir)
            let task = Task { try await client.uploadDirectory(localURL: source, to: "/r") }
            await server.waitUntil { $0.heldCount > 0 }
            server.disconnect()
            do {
                _ = try await task.value
                Issue.record("Expected a failure")
            } catch let error as SFTPError {
                #expect(isFatalTransferError(error))
            }
        }
    }
}
