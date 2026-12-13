import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPDownloadTests {
    private func makeServer(_ files: [String: Data] = [:]) -> MemoryServer {
        let server = MemoryServer()
        server.configure { server in
            for (path, data) in files {
                server.setFile(path, data)
            }
        }
        return server
    }

    @Test func reversedRepliesAssembleInOrder() async throws {
        let bytes = patternData(count: 256 * 1024)
        let server = makeServer(["/a": bytes])
        server.configure { $0.intercept = { request, _ in readRequest(request) == nil ? .handle : .hold } }
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("out.bin")
            let task = Task { try await client.download(remotePath: "/a", to: target) }
            await server.waitUntil { $0.heldCount == 8 }
            server.configure { $0.intercept = nil }
            #expect(server.releaseHeld(reversed: true) == 8)
            _ = try await task.value
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test func shortReadsAreReassembled() async throws {
        let bytes = patternData(count: 100_000)
        let server = makeServer(["/a": bytes])
        server.configure { $0.maxReadChunk = 1000 }
        try await withTransfer(server) { client, _, dir in
            let target = dir.appendingPathComponent("out.bin")
            try await client.download(remotePath: "/a", to: target)
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test func missingRemoteLeavesTheExistingTargetAlone() async throws {
        try await withTransfer { client, _, dir in
            let target = dir.appendingPathComponent("target.bin")
            try Data("precious".utf8).write(to: target)
            await expectServerStatus(.noSuchFile) {
                try await client.download(
                    remotePath: "/missing", to: target,
                    options: SFTPTransferOptions(conflict: .overwrite, atomic: false)
                )
            }
            #expect(try Data(contentsOf: target) == Data("precious".utf8))
            #expect(try localNames(dir) == ["target.bin"])
        }
    }

    @Test func aDirectoryTargetIsNeverReplacedByAFile() async throws {
        let server = makeServer(["/a": Data("x".utf8)])
        try await withTransfer(server) { client, _, dir in
            let target = dir.appendingPathComponent("target")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try Data("inner".utf8).write(to: target.appendingPathComponent("inner.txt"))
            for policy in [SFTPConflictPolicy.fail, .overwrite, .skip, .resume] {
                await expectError(.typeMismatch(path: "target")) {
                    try await client.download(
                        remotePath: "/a", to: target, options: SFTPTransferOptions(conflict: policy)
                    )
                }
            }
            #expect(try localNames(target) == ["inner.txt"])
            #expect(try localNames(dir) == ["target"])
        }
    }

    @Test func aRemoteDirectoryIsNotDownloadedAsAFile() async throws {
        let server = MemoryServer()
        server.configure { $0.setDirectory("/d") }
        try await withTransfer(server) { client, server, dir in
            await expectError(.typeMismatch(path: "/d")) {
                try await client.download(remotePath: "/d", to: dir.appendingPathComponent("out"))
            }
            let remaining = try localNames(dir)
            #expect(remaining.isEmpty)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func conflictPoliciesDecideWhatHappensToAnExistingFile() async throws {
        let server = makeServer(["/a": Data("new".utf8)])
        try await withTransfer(server) { client, _, dir in
            let target = dir.appendingPathComponent("target")
            try Data("old".utf8).write(to: target)
            await expectError(.conflict(path: "target")) {
                try await client.download(remotePath: "/a", to: target)
            }
            #expect(try Data(contentsOf: target) == Data("old".utf8))
            let skipped = try await client.download(
                remotePath: "/a", to: target, options: SFTPTransferOptions(conflict: .skip)
            )
            #expect(skipped == .skipped(.alreadyExists))
            #expect(try Data(contentsOf: target) == Data("old".utf8))
            let replaced = try await client.download(
                remotePath: "/a", to: target, options: SFTPTransferOptions(conflict: .overwrite)
            )
            #expect(replaced == .transferred(bytes: 3, attributeError: nil))
            #expect(try Data(contentsOf: target) == Data("new".utf8))
            #expect(try localNames(dir) == ["target"])
        }
    }

    @Test func aSymlinkTargetIsReplacedNotFollowed() async throws {
        let server = makeServer(["/a": Data("new".utf8)])
        try await withTransfer(server) { client, _, dir in
            let outside = dir.appendingPathComponent("outside")
            try Data("outside".utf8).write(to: outside)
            let target = dir.appendingPathComponent("target")
            try FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: outside.path)
            for atomic in [true, false] {
                try await client.download(
                    remotePath: "/a", to: target,
                    options: SFTPTransferOptions(conflict: .overwrite, atomic: atomic)
                )
                #expect(try Data(contentsOf: outside) == Data("outside".utf8))
                #expect(try Data(contentsOf: target) == Data("new".utf8))
                try FileManager.default.removeItem(at: target)
                try FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: outside.path)
            }
        }
    }

    @Test func failureInTheMiddleKeepsTheOldTargetAndClosesTheHandle() async throws {
        let server = makeServer(["/a": patternData(count: 100_000)])
        let reads = Counter()
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.read.rawValue, reads.increment() > 2 else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .permissionDenied)])
            }
        }
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("target")
            try Data("old".utf8).write(to: target)
            await expectServerStatus(.permissionDenied) {
                try await client.download(
                    remotePath: "/a", to: target,
                    options: SFTPTransferOptions(chunkSize: 1024, conflict: .overwrite)
                )
            }
            #expect(try Data(contentsOf: target) == Data("old".utf8))
            #expect(try localNames(dir) == ["target"])
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func cancellingEndsWithNoPartialFileAndNoOpenHandle() async throws {
        let server = makeServer(["/a": patternData(count: 100_000)])
        server.configure { $0.intercept = { request, _ in readRequest(request) == nil ? .handle : .hold } }
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("target")
            let task = Task { try await client.download(remotePath: "/a", to: target) }
            await server.waitUntil { $0.heldCount > 0 }
            task.cancel()
            await expectCancellation { _ = try await task.value }
            let remaining = try localNames(dir)
            #expect(remaining.isEmpty)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func overwritingNeverWritesIntoTheExistingFileOrItsHardLinks() async throws {
        let server = makeServer(["/a": Data("new content".utf8)])
        server.configure { $0.intercept = { request, _ in readRequest(request) == nil ? .handle : .hold } }
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("target")
            try writeLocalFile(at: target, bytes: Data("old".utf8))
            try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: target.path)
            let alias = dir.appendingPathComponent("alias")
            try FileManager.default.linkItem(at: target, to: alias)
            let task = Task {
                try await client.download(
                    remotePath: "/a", to: target, options: SFTPTransferOptions(conflict: .overwrite, atomic: false)
                )
            }
            await server.waitUntil { $0.heldCount == 1 }
            #expect(try Data(contentsOf: target) == Data("old".utf8))
            #expect(try Data(contentsOf: alias) == Data("old".utf8))
            server.configure { $0.intercept = nil }
            server.releaseHeld()
            _ = try await task.value
            #expect(try Data(contentsOf: target) == Data("new content".utf8))
            #expect(try Data(contentsOf: alias) == Data("old".utf8))
            #expect(try localMode(target) == 0o644 & ~(try localCreationMask(dir)))
            #expect(try localMode(alias) == 0o666)
        }
    }

    @Test func missingParentDirectoriesArePrivateUntilTheDownloadEnds() async throws {
        let server = makeServer(["/a": Data("x".utf8)])
        server.configure { $0.intercept = { request, _ in readRequest(request) == nil ? .handle : .hold } }
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("one/two/out.bin")
            let task = Task { try await client.download(remotePath: "/a", to: target) }
            await server.waitUntil { $0.heldCount == 1 }
            #expect(try localMode(dir.appendingPathComponent("one")) == 0o700)
            #expect(try localMode(dir.appendingPathComponent("one/two")) == 0o700)
            server.configure { $0.intercept = nil }
            server.releaseHeld()
            _ = try await task.value
            let mask = try localCreationMask(dir)
            #expect(try localMode(dir.appendingPathComponent("one")) == 0o777 & ~mask)
            #expect(try localMode(dir.appendingPathComponent("one/two")) == 0o777 & ~mask)
        }
    }

    @Test func createdFilesAreNeverWiderThanTheRemoteMode() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/private", Data("a".utf8), mode: 0o600)
            $0.setFile("/shared", Data("a".utf8), mode: 0o644)
            $0.setFile("/script", Data("a".utf8), mode: 0o755)
            $0.setFile("/odd", Data("a".utf8), mode: 0o4755)
        }
        try await withTransfer(server) { client, _, dir in
            let umask = try localCreationMask(dir)
            for (name, remote) in [("private", 0o600), ("shared", 0o644), ("script", 0o755), ("odd", 0o755)] as [(String, UInt32)] {
                let plain = dir.appendingPathComponent("plain-\(name)")
                try await client.download(remotePath: "/\(name)", to: plain)
                #expect(try localMode(plain) == remote & ~umask)
                let kept = dir.appendingPathComponent("kept-\(name)")
                try await client.download(
                    remotePath: "/\(name)", to: kept, options: SFTPTransferOptions(preserveAttributes: true)
                )
                #expect(try localMode(kept) == remote & ~umask)
            }
        }
    }

    @Test func partialNamesDoNotCollideWithUserFiles() async throws {
        let server = makeServer(["/report.pdf": Data("remote".utf8)])
        try await withTransfer(server) { client, _, dir in
            let bystander = dir.appendingPathComponent("report.pdf.sftp-part")
            try Data("mine".utf8).write(to: bystander)
            try await client.download(remotePath: "/report.pdf", to: dir.appendingPathComponent("report.pdf"))
            #expect(try Data(contentsOf: bystander) == Data("mine".utf8))
            #expect(try localNames(dir) == ["report.pdf", "report.pdf.sftp-part"])
        }
    }

    @Test func aVeryLongNameStillDownloads() async throws {
        let name = String(repeating: "n", count: 250)
        let server = makeServer(["/" + name: Data("long".utf8)])
        try await withTransfer(server) { client, _, dir in
            try await client.download(remotePath: "/" + name, to: dir.appendingPathComponent(name))
            #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == Data("long".utf8))
        }
    }

    @Test func concurrentDownloadsToOneTargetNeverMixContent() async throws {
        let first = Data(repeating: 0x41, count: 200_000)
        let second = Data(repeating: 0x42, count: 200_000)
        let server = makeServer(["/a": first, "/b": second])
        try await withTransfer(server) { client, _, dir in
            let target = dir.appendingPathComponent("target")
            try await withThrowingTaskGroup(of: Void.self) { group in
                for remote in ["/a", "/b"] {
                    group.addTask {
                        try await client.download(
                            remotePath: remote, to: target,
                            options: SFTPTransferOptions(chunkSize: 4096, conflict: .overwrite)
                        )
                    }
                }
                try await group.waitForAll()
            }
            let result = try Data(contentsOf: target)
            #expect(result == first || result == second)
            #expect(try localNames(dir) == ["target"])
        }
    }

    @Test func aLateReplyCannotGrowTheStagedDataWithoutBound() async throws {
        let size = 1024 * 1024
        let server = makeServer(["/a": patternData(count: size)])
        let highest = Counter()
        let held = Counter()
        server.configure {
            $0.intercept = { request, _ in
                guard let read = readRequest(request) else {
                    return .handle
                }
                if read.offset == 0, held.value == 0 {
                    held.increment()
                    return .hold
                }
                if held.value > 0 {
                    highest.raise(to: Int(read.offset) + Int(read.length))
                }
                return .handle
            }
        }
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("target")
            let options = SFTPTransferOptions(pipelineDepth: 4, chunkSize: 1024)
            let task = Task { try await client.download(remotePath: "/a", to: target, options: options) }
            await server.waitUntil { $0.heldCount == 1 }
            for _ in 0..<50 {
                _ = try await client.stat("/")
            }
            let requestedAhead = highest.maximum
            #expect(server.releaseHeld() == 1)
            _ = try await task.value
            #expect(try Data(contentsOf: target) == patternData(count: size))
            #expect(requestedAhead <= 4 * 1024)
        }
    }

    @Test func defaultPipelineKeepsSixtyFourRequestsInFlight() async throws {
        #expect(SFTPTransferOptions().pipelineDepth == 64)
        let server = makeServer(["/a": patternData(count: 4 * 1024 * 1024)])
        server.configure { $0.intercept = { request, _ in readRequest(request) == nil ? .handle : .hold } }
        try await withTransfer(server) { client, server, dir in
            let task = Task { try await client.download(remotePath: "/a", to: dir.appendingPathComponent("t")) }
            await server.waitUntil { $0.heldCount == 64 }
            server.configure { $0.intercept = nil }
            #expect(server.releaseHeld() == 64)
            _ = try await task.value
            #expect(server.peakHeld == 64)
        }
    }

    @Test func chunkSizeIsLimitedToWhatTheServerAccepts() async throws {
        let server = makeServer(["/a": patternData(count: 300_000)])
        let largest = Counter()
        server.configure {
            $0.maxReadChunk = Int.max
            $0.intercept = { request, _ in
                if let read = readRequest(request) {
                    largest.raise(to: Int(read.length))
                }
                return .handle
            }
        }
        try await withTransfer(server) { client, _, dir in
            try await client.download(
                remotePath: "/a", to: dir.appendingPathComponent("t"),
                options: SFTPTransferOptions(chunkSize: 8 * 1024 * 1024)
            )
            #expect(largest.maximum == 65_536)
        }
        let plain = makeServer(["/a": patternData(count: 600_000)])
        plain.configure { $0.extensions = [:]; $0.intercept = { request, _ in
            if let read = readRequest(request) {
                largest.raise(to: Int(read.length))
            }
            return .handle
        } }
        try await withTransfer(plain) { client, _, dir in
            try await client.download(
                remotePath: "/a", to: dir.appendingPathComponent("t"),
                options: SFTPTransferOptions(chunkSize: 8 * 1024 * 1024)
            )
            #expect(largest.maximum == SFTPProtocol.maximumWriteLength)
        }
    }

    @Test func aChunkAfterAnEarlyEndOfFileIsAnErrorNotAShortFile() async throws {
        let server = makeServer(["/a": patternData(count: 4096)])
        server.configure {
            $0.intercept = { request, server in
                if request.type == SFTPPacketType.fstat.rawValue {
                    return .reply([server.attributesPacket(request.id, SFTPAttributes(permissions: 0o100644))])
                }
                guard let read = readRequest(request) else {
                    return .handle
                }
                if read.offset == 0 {
                    return .reply([server.statusPacket(request.id, .endOfFile)])
                }
                return .reply([server.dataPacket(request.id, Data(count: Int(read.length)))])
            }
        }
        try await withTransfer(server) { client, _, dir in
            await expectError(.unexpectedEndOfFile) {
                try await client.download(
                    remotePath: "/a", to: dir.appendingPathComponent("t"),
                    options: SFTPTransferOptions(pipelineDepth: 4, chunkSize: 1024)
                )
            }
            let remaining = try localNames(dir)
            #expect(remaining.isEmpty)
        }
    }

    @Test func aFileThatEndsBeforeItsReportedSizeFails() async throws {
        let server = makeServer(["/a": patternData(count: 5000)])
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.fstat.rawValue else {
                    return .handle
                }
                return .reply([
                    server.attributesPacket(request.id, SFTPAttributes(size: 9000, permissions: 0o100644))
                ])
            }
        }
        try await withTransfer(server) { client, server, dir in
            await expectError(.unexpectedEndOfFile) {
                try await client.download(remotePath: "/a", to: dir.appendingPathComponent("t"))
            }
            let remaining = try localNames(dir)
            #expect(remaining.isEmpty)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func resumeContinuesAPartialAndFetchesTheTailAgain() async throws {
        let bytes = patternData(count: 200_000)
        let server = makeServer(["/a": bytes])
        try await withTransfer(server) { client, server, dir in
            let target = dir.appendingPathComponent("target")
            let attributes = try await client.stat("/a")
            let partialName = PartialName.deterministic(
                for: Data("target".utf8), source: Data("/a".utf8), size: 200_000,
                modified: attributes.modifiedAt ?? 0
            )
            var partial = Data(bytes.prefix(150_000))
            partial.replaceSubrange(146_000..<150_000, with: Data(count: 4000))
            try partial.write(to: dir.appendingPathComponent(String(decoding: partialName, as: UTF8.self)))
            let options = SFTPTransferOptions(pipelineDepth: 4, chunkSize: 1024, conflict: .resume)
            let outcome = try await client.download(remotePath: "/a", to: target, options: options)
            #expect(try Data(contentsOf: target) == bytes)
            #expect(try localNames(dir) == ["target"])
            guard case .transferred(let moved, _) = outcome else {
                Issue.record("Expected a transfer")
                return
            }
            #expect(moved == 200_000 - 145_904)
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func resumeOfACompletePartialStillAppliesAttributes() async throws {
        let bytes = patternData(count: 5000)
        let server = MemoryServer()
        server.configure {
            $0.setFile("/a", bytes, mode: 0o640)
            $0.nodes["/a"]?.mtime = 1_500_000_000
        }
        try await withTransfer(server) { client, _, dir in
            let partialName = PartialName.deterministic(
                for: Data("target".utf8), source: Data("/a".utf8), size: 5000, modified: 1_500_000_000
            )
            try bytes.write(to: dir.appendingPathComponent(String(decoding: partialName, as: UTF8.self)))
            let target = dir.appendingPathComponent("target")
            try await client.download(
                remotePath: "/a", to: target,
                options: SFTPTransferOptions(conflict: .resume, preserveAttributes: true)
            )
            #expect(try Data(contentsOf: target) == bytes)
            #expect(try localMode(target) == 0o640 & ~(try localCreationMask(dir)))
            let values = try FileManager.default.attributesOfItem(atPath: target.path)
            #expect((values[.modificationDate] as? Date)?.timeIntervalSince1970 == 1_500_000_000)
        }
    }

    @Test func resumeDoesNotTrustAPartialOfAnotherFile() async throws {
        let bytes = patternData(count: 5000)
        let server = makeServer(["/a": bytes])
        try await withTransfer(server) { client, _, dir in
            let stale = PartialName.deterministic(
                for: Data("target".utf8), source: Data("/a".utf8), size: 4000, modified: 1_600_000_000
            )
            try Data(repeating: 0xFF, count: 4000).write(
                to: dir.appendingPathComponent(String(decoding: stale, as: UTF8.self))
            )
            let target = dir.appendingPathComponent("target")
            try await client.download(
                remotePath: "/a", to: target, options: SFTPTransferOptions(conflict: .resume)
            )
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test func resumeOnAFinishedTargetIsCompleteOrAConflict() async throws {
        let bytes = patternData(count: 5000)
        let server = makeServer(["/a": bytes])
        try await withTransfer(server) { client, _, dir in
            let target = dir.appendingPathComponent("target")
            try bytes.write(to: target)
            let options = SFTPTransferOptions(conflict: .resume)
            #expect(try await client.download(remotePath: "/a", to: target, options: options) == .skipped(.alreadyComplete))
            try Data(count: 10).write(to: target)
            await expectError(.conflict(path: "target")) {
                try await client.download(remotePath: "/a", to: target, options: options)
            }
            #expect(try Data(contentsOf: target) == Data(count: 10))
        }
    }

    @Test func resumeWithoutAtomicContinuesAShorterTarget() async throws {
        let bytes = patternData(count: 50_000)
        let server = makeServer(["/a": bytes])
        try await withTransfer(server) { client, _, dir in
            let target = dir.appendingPathComponent("target")
            try bytes.prefix(30_000).write(to: target)
            try await client.download(
                remotePath: "/a", to: target,
                options: SFTPTransferOptions(conflict: .resume, atomic: false)
            )
            #expect(try Data(contentsOf: target) == bytes)
            try Data(count: 60_000).write(to: target)
            await expectError(.conflict(path: "target")) {
                try await client.download(
                    remotePath: "/a", to: target,
                    options: SFTPTransferOptions(conflict: .resume, atomic: false)
                )
            }
        }
    }

    @Test func aFailedResumeKeepsThePartial() async throws {
        let bytes = patternData(count: 100_000)
        let server = makeServer(["/a": bytes])
        let reads = Counter()
        server.configure {
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.read.rawValue, reads.increment() > 3 else {
                    return .handle
                }
                return .reply([server.statusPacket(request.id, .failure)])
            }
        }
        try await withTransfer(server) { client, _, dir in
            await expectServerStatus(.failure) {
                try await client.download(
                    remotePath: "/a", to: dir.appendingPathComponent("target"),
                    options: SFTPTransferOptions(chunkSize: 1024, conflict: .resume)
                )
            }
            let names = try localNames(dir)
            #expect(names.count == 1)
            #expect(names[0].hasPrefix(".target.") && names[0].hasSuffix(".sftp-part"))
        }
    }

    @Test func progressCountsFilesAndBytes() async throws {
        let server = makeServer(["/a": patternData(count: 300_000)])
        try await withTransfer(server) { client, _, dir in
            let (stream, continuation) = SFTPClient.makeProgressStream()
            try await client.download(
                remotePath: "/a", to: dir.appendingPathComponent("t"), progress: continuation
            )
            var updates: [SFTPTransferProgress] = []
            for await update in stream {
                updates.append(update)
            }
            let last = try #require(updates.last)
            #expect(last.completedBytes == 300_000)
            #expect(last.totalBytes == 300_000)
            #expect(last.completedFiles == 1)
            #expect(last.totalFiles == 1)
            #expect(last.isTotalFinal)
            #expect(updates.map(\.completedBytes).isMonotonic)
        }
    }

    @Test func aLocalFailureIsTypedWithItsPath() async throws {
        let server = makeServer(["/a": Data("x".utf8)])
        try await withTransfer(server) { client, _, dir in
            let blocker = dir.appendingPathComponent("blocker")
            try Data("file".utf8).write(to: blocker)
            do {
                try await client.download(remotePath: "/a", to: blocker.appendingPathComponent("out"))
                Issue.record("Expected a failure")
            } catch let error as SFTPError {
                guard case .localFailure(let path, _) = error else {
                    Issue.record("Wrong error: \(error)")
                    return
                }
                #expect(path.hasSuffix("blocker"))
            }
        }
    }
}
