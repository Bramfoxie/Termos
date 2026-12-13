import Darwin
import Foundation
import Testing

@testable import TermosAI

private final class Scratch {
    let root: String

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = AILocalPaths.realPath(base.path) ?? base.path
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    func path(_ name: String) -> String { root + "/" + name }

    func write(_ name: String, _ text: String) throws -> String {
        let target = path(name)
        try Data(text.utf8).write(to: URL(fileURLWithPath: target))
        return target
    }

    func contents(_ name: String) -> String? {
        FileManager.default.contents(atPath: path(name)).map { String(decoding: $0, as: UTF8.self) }
    }

    var entries: [String] { (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] }
}

@Test func sourceResolvesSymlinksAndRelativeParts() throws {
    let scratch = try Scratch()
    try FileManager.default.createDirectory(atPath: scratch.path("a"), withIntermediateDirectories: true)
    let target = try scratch.write("a/file", "abc")
    try FileManager.default.createSymbolicLink(atPath: scratch.path("link"), withDestinationPath: "a/file")
    let resolved = AILocalPaths.resolveSource(scratch.path("a/../link"))
    #expect(resolved.path == target)
    #expect(resolved.byteCount == 3)
    #expect(resolved.identity != nil)
}

@Test func missingSourceRevealsNothing() throws {
    let scratch = try Scratch()
    let resolved = AILocalPaths.resolveSource(scratch.path("missing/../nothing"))
    #expect(resolved.identity == nil)
    #expect(resolved.byteCount == nil)
    #expect(throws: AILocalFileError.unavailable) { try AILocalPaths.openSource(resolved) }
}

@Test func readerStreamsInBoundedChunks() async throws {
    let scratch = try Scratch()
    let size = 3 * 1024 * 1024 + 17
    let path = scratch.path("big")
    try Data(repeating: 0x61, count: size).write(to: URL(fileURLWithPath: path))
    let reader = try AILocalPaths.openSource(AILocalPaths.resolveSource(path))
    var total = 0
    var largest = 0
    while true {
        let chunk = try await reader.read(maxLength: 256 * 1024)
        if chunk.isEmpty { break }
        total += chunk.count
        largest = max(largest, chunk.count)
    }
    reader.close()
    #expect(total == size)
    #expect(largest <= 256 * 1024)
}

@Test func sourceIsRejectedWhenReplacedAfterApproval() throws {
    let scratch = try Scratch()
    let path = try scratch.write("f", "original")
    let approved = AILocalPaths.resolveSource(path)
    try FileManager.default.removeItem(atPath: path)
    _ = try scratch.write("f", "original")
    #expect(throws: AILocalFileError.changed) { try AILocalPaths.openSource(approved) }
}

@Test func sourceIsRejectedWhenResizedAfterApproval() throws {
    let scratch = try Scratch()
    let path = try scratch.write("f", "original")
    let approved = AILocalPaths.resolveSource(path)
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("more".utf8))
    try handle.close()
    #expect(throws: AILocalFileError.changed) { try AILocalPaths.openSource(approved) }
}

@Test func sourceThatAppearsAfterApprovalIsRejected() throws {
    let scratch = try Scratch()
    let path = scratch.path("late")
    let approved = AILocalPaths.resolveSource(path)
    _ = try scratch.write("late", "x")
    #expect(throws: AILocalFileError.unavailable) { try AILocalPaths.openSource(approved) }
}

@Test func sourceSwappedForSymlinkIsRejected() throws {
    let scratch = try Scratch()
    let path = try scratch.write("f", "original")
    let other = try scratch.write("other", "secret")
    let approved = AILocalPaths.resolveSource(path)
    try FileManager.default.removeItem(atPath: path)
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: other)
    #expect(throws: AILocalFileError.self) { try AILocalPaths.openSource(approved) }
}

@Test func fifoIsNotOpened() throws {
    let scratch = try Scratch()
    let path = scratch.path("pipe")
    #expect(mkfifo(path, 0o600) == 0)
    let approved = AILocalPaths.resolveSource(path)
    #expect(approved.byteCount == nil)
    #expect(throws: AILocalFileError.unavailable) { try AILocalPaths.openSource(approved) }
}

@Test func destinationResolvesParentOfMissingFile() throws {
    let scratch = try Scratch()
    try FileManager.default.createSymbolicLink(
        atPath: scratch.path("dir-link"), withDestinationPath: scratch.root)
    let resolved = AILocalPaths.resolveDestination(scratch.path("dir-link/new.txt"))
    #expect(resolved.path == scratch.path("new.txt"))
    #expect(resolved.identity == nil)
    #expect(!resolved.replacesExisting)
}

@Test func destinationReportsExistingFileAsReplaced() throws {
    let scratch = try Scratch()
    _ = try scratch.write("old", "x")
    let resolved = AILocalPaths.resolveDestination(scratch.path("old"))
    #expect(resolved.replacesExisting)
}

@Test func writerCreatesNewFileAtomically() async throws {
    let scratch = try Scratch()
    let approved = AILocalPaths.resolveDestination(scratch.path("out"))
    let writer = try AILocalPaths.openDestination(approved)
    try await writer.write(Data("hello ".utf8))
    try await writer.write(Data("world".utf8))
    #expect(scratch.contents("out") == nil)
    try await writer.commit()
    #expect(scratch.contents("out") == "hello world")
    #expect(scratch.entries == ["out"])
}

@Test func writerReplacesApprovedFileAndKeepsItsMode() async throws {
    let scratch = try Scratch()
    let path = try scratch.write("out", "old")
    #expect(chmod(path, 0o600) == 0)
    let approved = AILocalPaths.resolveDestination(path)
    let writer = try AILocalPaths.openDestination(approved)
    try await writer.write(Data("new".utf8))
    try await writer.commit()
    #expect(scratch.contents("out") == "new")
    var info = Darwin.stat()
    #expect(stat(path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o600)
}

@Test func writerRefusesDestinationReplacedAfterApproval() async throws {
    let scratch = try Scratch()
    let path = try scratch.write("out", "old")
    let approved = AILocalPaths.resolveDestination(path)
    let writer = try AILocalPaths.openDestination(approved)
    try await writer.write(Data("new".utf8))
    try FileManager.default.removeItem(atPath: path)
    _ = try scratch.write("out", "someone else")
    await #expect(throws: AILocalFileError.changed) { try await writer.commit() }
    #expect(scratch.contents("out") == "someone else")
    #expect(scratch.entries == ["out"])
}

@Test func writerRefusesDestinationCreatedAfterApproval() async throws {
    let scratch = try Scratch()
    let approved = AILocalPaths.resolveDestination(scratch.path("out"))
    let writer = try AILocalPaths.openDestination(approved)
    try await writer.write(Data("new".utf8))
    _ = try scratch.write("out", "someone else")
    await #expect(throws: AILocalFileError.changed) { try await writer.commit() }
    #expect(scratch.contents("out") == "someone else")
    #expect(scratch.entries == ["out"])
}

@Test func abortedWriterLeavesNothingBehind() async throws {
    let scratch = try Scratch()
    let writer = try AILocalPaths.openDestination(AILocalPaths.resolveDestination(scratch.path("out")))
    try await writer.write(Data("partial".utf8))
    writer.abort()
    #expect(scratch.entries.isEmpty)
}

@Test func memorySinkStopsAtItsLimit() async throws {
    let sink = AIMemorySink(limit: 10)
    try await sink.write(Data(repeating: 1, count: 6))
    await #expect(throws: AIServiceFailure.limitExceeded) {
        try await sink.write(Data(repeating: 2, count: 5))
    }
    await #expect(throws: AIServiceFailure.limitExceeded) {
        try await sink.write(Data(repeating: 3, count: 1))
    }
    #expect(sink.contents.count == 6)
    #expect(sink.overflowed)
}

@Test func downloadParentReplacementKeepsStagingInTheApprovedDirectory() async throws {
    let scratch = try Scratch()
    let directory = scratch.path("parent")
    let moved = scratch.path("moved")
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
    let approved = AILocalPaths.resolveDestination(directory + "/out")
    let writer = try AILocalPaths.openDestination(approved)
    try await writer.write(Data("partial".utf8))
    try FileManager.default.moveItem(atPath: directory, toPath: moved)
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
    await #expect(throws: AILocalFileError.changed) { try await writer.commit() }
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: moved).isEmpty)
}

@Test func aRevokedDownloadCannotPublishItsStagedFile() async throws {
    let scratch = try Scratch()
    let approved = AILocalPaths.resolveDestination(scratch.path("out"))
    let writer = try AILocalPaths.openDestination(approved)
    try await writer.write(Data("partial".utf8))
    let gate = AIPublicationGate()
    gate.invalidate(generation: 1)
    await #expect(throws: AILocalFileError.cancelled) {
        try await writer.commit(gate: gate, generation: 0)
    }
    #expect(scratch.entries.isEmpty)
}

@Test func inlineSourceAcceptsAnIntMaxReadAfterOffsetAdvances() async throws {
    let source = AIMemorySource(Data([1, 2]))
    #expect(try await source.read(maxLength: 1) == Data([1]))
    #expect(try await source.read(maxLength: .max) == Data([2]))
    #expect(try await source.read(maxLength: .max).isEmpty)
}

@Test func uploadReaderFailsWhenTheApprovedFileChangesDuringStreaming() async throws {
    let scratch = try Scratch()
    let path = try scratch.write("source", "approved")
    let reader = try AILocalPaths.openSource(AILocalPaths.resolveSource(path))
    #expect(try await reader.read(maxLength: 1) == Data([97]))
    _ = try scratch.write("source", "different content")
    await #expect(throws: AIServiceFailure.localIO) { _ = try await reader.read(maxLength: 1) }
}

@Test func expirationCannotReplaceTheResultOfACommittedDownload() throws {
    let committed = AIRequestLifetime()
    try committed.commit {}
    #expect(!committed.abandon())

    let abandoned = AIRequestLifetime()
    #expect(abandoned.abandon())
    #expect(throws: AILocalFileError.cancelled) {
        try abandoned.commit { Issue.record("Expired operation reached publication") }
    }
}
