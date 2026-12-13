import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct LocalFileSystemTests {
    private func name(_ text: String) -> Data {
        Data(text.utf8)
    }

    @Test func protocolTimesAreClamped() {
        #expect(clampedProtocolTime(-86_400 * 365) == 0)
        #expect(clampedProtocolTime(0) == 0)
        #expect(clampedProtocolTime(1_700_000_000) == 1_700_000_000)
        #expect(clampedProtocolTime(Int(UInt32.max) + 1_000_000) == UInt32.max)
        #expect(clampedProtocolTime(Int.max) == UInt32.max)
    }

    @Test(arguments: [false, true])
    func downloadSyncUsesTheSelectedDurability(fullDurability: Bool) throws {
        #expect(!SFTPTransferOptions().fullDurability)
        let options = SFTPTransferOptions(fullDurability: fullDurability)
        var calls: [String] = []
        try synchronizeLocalFile(42, path: "file", fullDurability: options.fullDurability, fullSync: { fd in
            #expect(fd == 42)
            calls.append("full sync")
            return -1
        }, sync: { fd in
            #expect(fd == 42)
            calls.append("sync")
            return 0
        })
        #expect(calls == (fullDurability ? ["full sync", "sync"] : ["sync"]))
    }

    @Test func fileRoundTripAndClosedDescriptor() async throws {
        try await withTemporaryDirectory("local-file") { url in
            let directory = try LocalDirectory.open(path: url.path)
            let file = try directory.openFile(name("a"), flags: O_RDWR | O_CREAT | O_EXCL, mode: 0o600)
            try file.write(offset: 4, data: Data("tail".utf8))
            #expect(try file.read(offset: 0, length: 100) == Data([0, 0, 0, 0] + Array("tail".utf8)))
            #expect(try file.read(offset: 100, length: 10).isEmpty)
            try file.truncate(to: 2)
            #expect(try file.stat().size == 2)
            try file.synchronize()
            try file.close()
            try file.close()
            #expect(throws: SFTPError.localFailure(path: file.path, code: EBADF)) { try file.read(offset: 0, length: 1) }
        }
    }

    @Test func closingThePartialReleasesItsLockEvenIfADuplicateIsOpen() async throws {
        try await withTemporaryDirectory("local-lock") { url in
            let path = url.appendingPathComponent("partial").path
            let descriptor = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            try #require(descriptor >= 0)
            let file = LocalFileHandle(descriptor: descriptor, path: path)
            let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
            try #require(duplicate >= 0)
            defer { close(duplicate) }
            let directory = try LocalDirectory.open(path: url.path)
            let next = try directory.openFile(name("partial"), flags: O_RDWR)

            let locked = try file.lockExclusively()
            try #require(locked)
            #expect(try !next.lockExclusively())
            try file.close()
            #expect(try next.lockExclusively())
        }
    }

    @Test func creationMaskMatchesWhatTheKernelAppliesToNewFiles() async throws {
        try await withTemporaryDirectory("local-mask") { url in
            let directory = try LocalDirectory.open(path: url.path)
            let mask = try directory.creationMask()
            for (index, requested) in [UInt32(0o666), 0o777, 0o640].enumerated() {
                let file = try directory.openFile(
                    name("probe\(index)"), flags: O_RDWR | O_CREAT | O_EXCL, mode: requested
                )
                #expect(try file.stat().mode & 0o777 == requested & ~mask)
            }
            #expect(try localNames(url).count == 3)
        }
    }

    @Test func creationMaskLeavesNothingBehind() async throws {
        try await withTemporaryDirectory("local-mask-clean") { url in
            let directory = try LocalDirectory.open(path: url.path)
            _ = try directory.creationMask()
            #expect(try localNames(url).isEmpty)
        }
    }

    @Test func failureToRemoveTheMaskProbeIsReported() async throws {
        try await withTemporaryDirectory("local-mask-unlink") { url in
            func chmod(_ arguments: [String]) throws {
                let command = Process()
                command.executableURL = URL(fileURLWithPath: "/bin/chmod")
                command.arguments = arguments + [url.path]
                try command.run()
                command.waitUntilExit()
                try #require(command.terminationStatus == 0)
            }
            try chmod(["+a", "everyone deny delete_child"])
            defer { try? chmod(["-N"]) }
            let directory = try LocalDirectory.open(path: url.path)
            do {
                _ = try directory.creationMask()
                Issue.record("Expected removal of the mask probe to fail")
            } catch SFTPError.localFailure(let path, let code) {
                #expect(code == EACCES || code == EPERM)
                let leftover = try #require(localNames(url).first)
                #expect(path == url.appendingPathComponent(leftover).path)
            }
        }
    }

    @Test func noSourceFileChangesTheProcessUmask() throws {
        var sources = URL(fileURLWithPath: #filePath)
        sources.deleteLastPathComponent()
        sources.deleteLastPathComponent()
        sources.deleteLastPathComponent()
        sources.append(path: "Sources/TermosSFTP")
        let files = try FileManager.default.contentsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        #expect(!files.isEmpty)
        for file in files {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains("umask("), "\(file) calls umask")
        }
    }

    @Test func creationRefusesAnExistingNameExclusively() async throws {
        try await withTemporaryDirectory("local-excl") { url in
            let directory = try LocalDirectory.open(path: url.path)
            _ = try directory.openFile(name("a"), flags: O_RDWR | O_CREAT | O_EXCL)
            #expect(throws: SFTPError.localFailure(path: url.path + "/a", code: EEXIST)) {
                _ = try directory.openFile(name("a"), flags: O_RDWR | O_CREAT | O_EXCL)
            }
        }
    }

    @Test func directoryStreamDuplicationSetsCloseOnExecAtomically() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TermosSFTP/LocalFileSystem.swift")
        let source = try String(contentsOf: sources, encoding: .utf8)
        #expect(source.contains("fcntl(directoryDescriptor, F_DUPFD_CLOEXEC, 0)"))
        #expect(!source.contains("dup(directoryDescriptor)"))
    }

    @Test func linksInTheLastComponentAreNotFollowed() async throws {
        try await withTemporaryDirectory("local-links") { url in
            let outside = url.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let base = url.appendingPathComponent("base")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let directory = try LocalDirectory.open(path: base.path)
            try directory.makeSymlink(name("dir"), target: name(outside.path))
            try directory.makeSymlink(name("file"), target: name(outside.appendingPathComponent("secret").path))
            #expect(throws: SFTPError.self) { _ = try directory.openDirectory(name("dir")) }
            #expect(throws: SFTPError.self) {
                _ = try directory.openFile(name("file"), flags: O_WRONLY | O_CREAT)
            }
            #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("secret").path))
            let followed = try directory.openDirectory(name("dir"), followLinks: true)
            #expect(try followed.stat().isDirectory)
        }
    }

    @Test func statReportsLinksAndMissingNames() async throws {
        try await withTemporaryDirectory("local-stat") { url in
            let directory = try LocalDirectory.open(path: url.path)
            try directory.makeSymlink(name("link"), target: name("nowhere"))
            try directory.makeDirectory(name("dir"), mode: 0o700)
            #expect(try directory.stat(name("missing")) == nil)
            #expect(try directory.stat(name("link"))?.isSymbolicLink == true)
            #expect(try directory.stat(name("dir"))?.isDirectory == true)
            #expect(try directory.stat(name("link"), followLinks: true) == nil)
            #expect(try directory.readLink(name("link")) == name("nowhere"))
        }
    }

    @Test func renameRefusesToReplaceUnlessAsked() async throws {
        try await withTemporaryDirectory("local-rename") { url in
            let directory = try LocalDirectory.open(path: url.path)
            for item in ["a", "b"] {
                try directory.openFile(name(item), flags: O_RDWR | O_CREAT | O_EXCL).write(
                    offset: 0, data: name(item)
                )
            }
            #expect(throws: SFTPError.conflict(path: url.path + "/b")) {
                try directory.rename(from: name("a"), to: name("b"), replacing: false)
            }
            #expect(try directory.stat(name("a")) != nil)
            try directory.rename(from: name("a"), to: name("b"), replacing: true)
            #expect(try directory.stat(name("a")) == nil)
            let content = try directory.openFile(name("b"), flags: O_RDONLY).read(offset: 0, length: 10)
            #expect(content == name("a"))
        }
    }

    @Test func namesAreSortedAndWithoutDotEntries() async throws {
        try await withTemporaryDirectory("local-names") { url in
            let directory = try LocalDirectory.open(path: url.path)
            for item in ["b", "a", ".hidden", "c"] {
                try directory.makeDirectory(name(item), mode: 0o700)
            }
            let reader = try directory.nameReader()
            var names: [Data] = []
            while let batch = try reader.nextBatch(limit: 2) {
                #expect(batch.count <= 2)
                names.append(contentsOf: batch)
            }
            #expect(names.sorted { $0.lexicographicallyPrecedes($1) } == [".hidden", "a", "b", "c"].map(name))
            #expect(try reader.nextBatch(limit: 2) == nil)
        }
    }

    @Test func createdInodesIdentifyTheSameFileUnderEveryName() async throws {
        try await withTemporaryDirectory("local-inodes") { url in
            let directory = try LocalDirectory.open(path: url.path)
            let created = CreatedInodes()
            let file = try directory.openFile(name("a"), flags: O_RDWR | O_CREAT | O_EXCL)
            created.insert(try file.stat().id)
            #expect(link(url.appendingPathComponent("a").path, url.appendingPathComponent("b").path) == 0)
            let other = try directory.openFile(name("c"), flags: O_RDWR | O_CREAT | O_EXCL)
            #expect(try directory.stat(name("b")).map { created.contains($0.id) } == true)
            #expect(created.contains(try other.stat().id) == false)
        }
    }

    @Test func permissionsAndTimesAreApplied() async throws {
        try await withTemporaryDirectory("local-attributes") { url in
            let directory = try LocalDirectory.open(path: url.path)
            let file = try directory.openFile(name("a"), flags: O_RDWR | O_CREAT | O_EXCL)
            try file.setPermissions(0o640)
            try file.setTimes(accessed: 1_000_000, modified: 1_500_000_000)
            let info = try file.stat()
            #expect(info.mode & 0o777 == 0o640)
            #expect(info.modifiedAt == 1_500_000_000)
            try directory.setPermissions(0o750)
            #expect(try directory.stat().mode & 0o777 == 0o750)
        }
    }
}
