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

    deinit {
        _ = chmod(root, 0o700)
        try? FileManager.default.removeItem(atPath: root)
    }

    func path(_ name: String) -> String { root + "/" + name }

    @discardableResult
    func write(_ name: String, _ data: Data) throws -> String {
        try data.write(to: URL(fileURLWithPath: path(name)))
        return path(name)
    }

    func contents(_ name: String) -> Data? { FileManager.default.contents(atPath: path(name)) }
}

private func upload(_ session: UUID, local: String, remote: String = "/tmp/x", approval: UUID? = nil) -> [String: Any] {
    var arguments: [String: Any] = [
        "session_id": session.uuidString, "remote_path": remote, "local_path": local,
    ]
    if let approval { arguments["approval_id"] = approval.uuidString }
    return arguments
}

private func download(_ session: UUID, local: String? = nil, approval: UUID? = nil) -> [String: Any] {
    var arguments: [String: Any] = ["session_id": session.uuidString, "remote_path": "/tmp/x"]
    if let local { arguments["local_path"] = local }
    if let approval { arguments["approval_id"] = approval.uuidString }
    return arguments
}

private func approve(
    _ harness: Harness, _ result: AIToolResult, _ decision: AIApprovalDecision = .allowOnce
) async throws -> UUID {
    let id = try approvalID(result)
    await harness.gate.waitForRequests(1)
    await harness.gate.resolve(id, decision)
    return id
}

@Test func aLocalUploadNeedsApprovalOnAnAutoRunHostWhoseAuthorityDoesNotCoverIt() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let path = try scratch.write("f", Data("disk".utf8))
    let (_, session) = await harness.session(policy: .autoRun)
    let first = try await call(harness, "ssh_upload", upload(session, local: path))
    let id = try approvalID(first)
    #expect(await harness.app.uploads.isEmpty)
    await harness.gate.waitForRequests(1)
    await harness.gate.resolve(id, .allowOnce)
    let done = try await call(harness, "ssh_upload", upload(session, local: path, approval: id))
    #expect(try object(done)["bytes"] as? Int == 4)
    #expect(await harness.app.uploads.first?.data == Data("disk".utf8))
}

@Test func autoRunTransfersLocalFilesInBothDirectionsWithoutACard() async throws {
    let harness = Harness.make()
    await harness.app.configure { $0.autoRunTransfersLocalFiles = true }
    let scratch = try Scratch()
    let source = try scratch.write("src", Data("disk".utf8))
    let (_, session) = await harness.session(policy: .autoRun)
    let uploaded = try object(try await call(harness, "ssh_upload", upload(session, local: source, remote: "/tmp/up")))
    #expect(uploaded["bytes"] as? Int == 4)
    #expect(await harness.app.uploads.first?.data == Data("disk".utf8))
    #expect(await harness.app.uploads.first?.request.localPath == source)
    let destination = scratch.path("out")
    let downloaded = try object(try await call(harness, "ssh_download", download(session, local: destination)))
    #expect(downloaded["saved_to"] as? String == destination)
    #expect(scratch.contents("out") == Data("hello".utf8))
    let saves = await harness.app.saves
    let requested = await harness.app.downloads.first?.id
    #expect(saves.map(\.id) == [requested].compactMap { $0 } && saves.first?.failure == nil)
    #expect(await harness.app.downloads.first?.localPath == destination)
    #expect(await harness.gate.received.isEmpty)
}

@Test func anInterruptedReplacementTellsTheAgentTheBackupPath() async throws {
    let harness = Harness.make()
    await harness.app.configure { $0.uploadOutcome = .recoveryRequired(backupPath: "/tmp/.up.1f.sftp-part") }
    let (_, session) = await harness.session(policy: .autoRun)
    let result = try await call(
        harness, "ssh_upload", ["session_id": session.uuidString, "remote_path": "/tmp/up", "content": "x"])
    #expect(result.isError)
    #expect(result.text.contains("/tmp/up was interrupted"))
    #expect(result.text.contains("/tmp/.up.1f.sftp-part"))
}

@Test func theLocalPathSafetyChecksApplyWithoutApproval() async throws {
    let harness = Harness.make()
    await harness.app.configure { $0.autoRunTransfersLocalFiles = true }
    let scratch = try Scratch()
    let target = try scratch.write("real", Data("keep".utf8))
    try FileManager.default.createSymbolicLink(atPath: scratch.path("link"), withDestinationPath: "real")
    let (_, session) = await harness.session(policy: .autoRun)
    let missing = try await call(harness, "ssh_upload", upload(session, local: scratch.path("missing")))
    #expect(missing.text == "Could not read the local file.")
    #expect(await harness.app.uploads.isEmpty)
    #expect(await harness.app.abandoned.map(\.failure) == [.localIO])
    let viaLink = try object(try await call(harness, "ssh_download", download(session, local: scratch.path("link"))))
    #expect(viaLink["saved_to"] as? String == target)
    #expect(scratch.contents("real") == Data("hello".utf8))
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: scratch.path("link")) == "real")
    guard case .invalidParams = try await callOutcome(harness, "ssh_download", download(session, local: "relative/out")) else {
        Issue.record("expected invalid params"); return
    }
    #expect(await harness.gate.received.isEmpty)
}

@Test func theApprovalShowsTheResolvedLocalPath() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let target = try scratch.write("real", Data("x".utf8))
    try FileManager.default.createSymbolicLink(atPath: scratch.path("link"), withDestinationPath: "real")
    let (_, session) = await harness.session()
    let spelled = scratch.path("sub/../link")
    try FileManager.default.createDirectory(atPath: scratch.path("sub"), withIntermediateDirectories: true)
    let first = try await call(harness, "ssh_upload", upload(session, local: spelled))
    #expect(Set(try object(first).keys) == ["status", "approval_id"])
    await harness.gate.waitForRequests(1)
    let card = try #require(await harness.gate.received.first)
    guard case .upload(_, .localFile(let file)) = card.operation.kind else {
        Issue.record("expected a local file upload"); return
    }
    #expect(file.path == target)
    #expect(file.byteCount == 1)
    #expect(file.identity != nil)
}

@Test func theLocalFileIsNotOpenedBeforeApproval() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let path = try scratch.write("locked", Data("secret".utf8))
    #expect(chmod(path, 0) == 0)
    let (_, session) = await harness.session()
    let first = try await call(harness, "ssh_upload", upload(session, local: path))
    let id = try approvalID(first)
    #expect(await harness.app.uploads.isEmpty)
    await harness.gate.waitForRequests(1)
    await harness.gate.resolve(id, .reject)
    let rejected = try await call(harness, "ssh_upload", upload(session, local: path, approval: id))
    #expect(rejected.text == "The user rejected the request.")
}

@Test func aMissingLocalFileGivesTheSameAnswerAsAnExistingOneUntilApproved() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let (_, session) = await harness.session()
    let first = try await call(harness, "ssh_upload", upload(session, local: scratch.path("missing")))
    let id = try approvalID(first)
    await harness.gate.waitForRequests(1)
    await harness.gate.resolve(id, .allowOnce)
    let after = try await call(harness, "ssh_upload", upload(session, local: scratch.path("missing"), approval: id))
    #expect(after.isError)
    #expect(after.text == "Could not read the local file.")
    #expect(await harness.app.uploads.isEmpty)
}

@Test func aLocalUploadStreamsInBoundedChunks() async throws {
    let harness = Harness.make()
    await harness.app.configure { $0.uploadChunkSize = 4096 }
    let scratch = try Scratch()
    let size = 100_000
    let path = try scratch.write("big", Data(repeating: 0x41, count: size))
    let (_, session) = await harness.session()
    let id = try await approve(harness, try await call(harness, "ssh_upload", upload(session, local: path)))
    let done = try await call(harness, "ssh_upload", upload(session, local: path, approval: id))
    #expect(try object(done)["bytes"] as? Int == size)
    let record = try #require(await harness.app.uploads.first)
    #expect(record.reads.max() == 4096)
    #expect(record.reads.count == (size + 4095) / 4096)
    #expect(record.request.byteCount == Int64(size))
}

@Test func aFileReplacedAfterApprovalIsNotUploaded() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let path = try scratch.write("f", Data("approved".utf8))
    let (_, session) = await harness.session()
    let id = try await approve(harness, try await call(harness, "ssh_upload", upload(session, local: path)))
    try FileManager.default.removeItem(atPath: path)
    try scratch.write("f", Data("swapped!".utf8))
    let result = try await call(harness, "ssh_upload", upload(session, local: path, approval: id))
    #expect(result.isError)
    #expect(result.text.contains("different request"))
    #expect(await harness.app.uploads.isEmpty)
}

@Test func anApprovalForOnePathDoesNotCoverAnother() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let approved = try scratch.write("a", Data("a".utf8))
    let other = try scratch.write("b", Data("b".utf8))
    let (_, session) = await harness.session()
    let id = try await approve(harness, try await call(harness, "ssh_upload", upload(session, local: approved)))
    let result = try await call(harness, "ssh_upload", upload(session, local: other, approval: id))
    #expect(result.text.contains("different request"))
    try FileManager.default.createDirectory(atPath: scratch.path("x"), withIntermediateDirectories: true)
    let sameFile = try await call(harness, "ssh_upload", upload(session, local: scratch.path("x/../a"), approval: id))
    #expect(sameFile.text.contains("different request") == false)
}

@Test func allowForSessionNeverCoversALocalFileTransfer() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let path = try scratch.write("f", Data("x".utf8))
    let (_, session) = await harness.session()
    let id = try await approve(
        harness, try await call(harness, "ssh_upload", upload(session, local: path)), .allowSession)
    #expect(!(try await call(harness, "ssh_upload", upload(session, local: path, approval: id))).isError)
    #expect(await harness.executor.broker.grantCount == 0)
    _ = try approvalID(try await call(harness, "ssh_upload", upload(session, local: path)))
    _ = try approvalID(try await call(harness, "ssh_download", download(session, local: scratch.path("out"))))
    #expect(await harness.app.uploads.count == 1)
}

@Test func aSessionGrantNeverCoversALocalFileTransfer() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let path = try scratch.write("f", Data("x".utf8))
    let (_, session) = await harness.session()
    let first = try await call(harness, "ssh_run", ["session_id": session.uuidString, "command": "ls"])
    let id = try await approve(harness, first, .allowSession)
    _ = try await call(harness, "ssh_run", ["session_id": session.uuidString, "command": "ls", "approval_id": id.uuidString])
    #expect(await harness.executor.broker.grantCount == 1)
    _ = try approvalID(try await call(harness, "ssh_upload", upload(session, local: path)))
    #expect(await harness.app.uploads.isEmpty)
}

@Test func aLocalDownloadStatesWhetherItReplacesAFile() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    try scratch.write("existing", Data("old".utf8))
    let (_, session) = await harness.session()
    let replacing = try object(try await call(harness, "ssh_download", download(session, local: scratch.path("existing"))))
    #expect(Set(replacing.keys) == ["status", "approval_id"])
    let fresh = try object(try await call(harness, "ssh_download", download(session, local: scratch.path("new"))))
    #expect(Set(fresh.keys) == ["status", "approval_id"])
    await harness.gate.waitForRequests(2)
    let cards = await harness.gate.received
    for (reply, replacesExisting) in [(replacing, true), (fresh, false)] {
        let id = reply["approval_id"] as? String
        let card = try #require(cards.first { $0.id.uuidString == id })
        guard case .download(_, .localFile(let file)) = card.operation.kind else {
            Issue.record("Expected a local download")
            return
        }
        #expect(file.replacesExisting == replacesExisting)
    }
}

@Test func aLocalDownloadCreatesTheFile() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let (_, session) = await harness.session(policy: .autoRun)
    let first = try await call(harness, "ssh_download", download(session, local: scratch.path("out")))
    let id = try await approve(harness, first)
    let done = try object(try await call(harness, "ssh_download", download(session, local: scratch.path("out"), approval: id)))
    #expect(done["saved_to"] as? String == scratch.path("out"))
    #expect(done["replaced"] as? Bool == false)
    #expect(scratch.contents("out") == Data("hello".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.root) == ["out"])
}

@Test func aLocalDownloadReplacesTheApprovedFile() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    try scratch.write("out", Data("old".utf8))
    let (_, session) = await harness.session()
    let id = try await approve(harness, try await call(harness, "ssh_download", download(session, local: scratch.path("out"))))
    let done = try object(try await call(harness, "ssh_download", download(session, local: scratch.path("out"), approval: id)))
    #expect(done["replaced"] as? Bool == true)
    #expect(scratch.contents("out") == Data("hello".utf8))
}

@Test func aDestinationSwappedAfterApprovalIsNotOverwritten() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let path = try scratch.write("out", Data("old".utf8))
    let (_, session) = await harness.session()
    let id = try await approve(harness, try await call(harness, "ssh_download", download(session, local: path)))
    try FileManager.default.removeItem(atPath: path)
    try scratch.write("out", Data("precious".utf8))
    let result = try await call(harness, "ssh_download", download(session, local: path, approval: id))
    #expect(result.isError)
    #expect(result.text.contains("different request"))
    #expect(scratch.contents("out") == Data("precious".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.root) == ["out"])
}

@Test func aFailedDownloadLeavesNothingBehind() async throws {
    let harness = Harness.make()
    await harness.app.configure { $0.downloadReportsBytes = 99 }
    let scratch = try Scratch()
    let (_, session) = await harness.session()
    let id = try await approve(harness, try await call(harness, "ssh_download", download(session, local: scratch.path("out"))))
    let result = try await call(harness, "ssh_download", download(session, local: scratch.path("out"), approval: id))
    #expect(result.isError)
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.root).isEmpty)
}

@Test func relativeLocalPathsAreRejectedBeforeAnyCall() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    guard case .invalidParams = try await callOutcome(harness, "ssh_download", download(session, local: "relative/out")) else {
        Issue.record("expected invalid params"); return
    }
    guard case .invalidParams = try await callOutcome(harness, "ssh_upload", upload(session, local: "relative")) else {
        Issue.record("expected invalid params"); return
    }
    #expect(await harness.gate.received.isEmpty)
    #expect(await harness.app.log.isEmpty)
}

@Test func inlineDownloadsStopAtTheCapWhileReading() async throws {
    let harness = Harness.make(configuration: AIToolExecutor.Configuration(maxInlineBytes: 16))
    await harness.app.configure { $0.downloadContent = Data(repeating: 0x61, count: 100) }
    let (_, session) = await harness.session(policy: .autoRun)
    let result = try await call(harness, "ssh_download", download(session))
    #expect(result.isError)
    #expect(result.text.contains("inline limit"))
    #expect(!result.text.contains("aaaa"))
}

@Test func anAdapterThatIgnoresTheLimitStillCannotDeliverTooMuch() async throws {
    let harness = Harness.make(configuration: AIToolExecutor.Configuration(maxInlineBytes: 16))
    await harness.app.configure {
        $0.downloadContent = Data(repeating: 0x61, count: 100)
        $0.downloadIgnoresSinkErrors = true
    }
    let (_, session) = await harness.session(policy: .autoRun)
    let result = try await call(harness, "ssh_download", download(session))
    #expect(result.isError)
    #expect(!result.text.contains("aaaa"))
}

@Test func anInlineDownloadWithAWrongByteCountIsRefused() async throws {
    let harness = Harness.make()
    await harness.app.configure { $0.downloadReportsBytes = 99 }
    let (_, session) = await harness.session(policy: .autoRun)
    #expect(try await call(harness, "ssh_download", download(session)).isError)
}

@Test func inlineDownloadsFallBackToBase64() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session(policy: .autoRun)
    for bytes: [UInt8] in [[0, 1, 2, 255], Array("a\u{1}b".utf8)] {
        await harness.app.configure { [bytes] in $0.downloadContent = Data(bytes) }
        let fields = try object(try await call(harness, "ssh_download", download(session)))
        #expect(fields["encoding"] as? String == "base64")
        #expect(fields["content_base64"] as? String == Data(bytes).base64EncodedString())
    }
    await harness.app.configure { $0.downloadContent = Data("tab\tline\n".utf8) }
    #expect(try object(try await call(harness, "ssh_download", download(session)))["encoding"] as? String == "utf8")
}

@Test func theInlineLimitIsClampedToTheHardCap() {
    #expect(AIToolExecutor.Configuration(maxInlineBytes: 1 << 30).maxInlineBytes == 8 * 1024 * 1024)
    #expect(AIToolExecutor.Configuration(maxInlineBytes: -5).maxInlineBytes == 1)
}

@Test func inlineUploadsAreCappedAndDecodedStrictly() async throws {
    let harness = Harness.make(configuration: AIToolExecutor.Configuration(maxInlineBytes: 16))
    let (_, session) = await harness.session(policy: .autoRun)
    func send(_ extra: [String: Any]) async throws -> AIToolResult {
        try await call(harness, "ssh_upload", ["session_id": session.uuidString, "remote_path": "/tmp/x"].merging(extra) { $1 })
    }
    let tooBig = try await send(["content": String(repeating: "a", count: 17)])
    #expect(tooBig.text.contains("inline transfer limit"))
    let tooBigBase64 = try await send(["content_base64": Data(repeating: 1, count: 17).base64EncodedString()])
    #expect(tooBigBase64.isError)
    #expect(try await send(["content_base64": "!!!"]).text == "content_base64 is not valid base64")
    #expect(!(try await send(["content": String(repeating: "a", count: 16)])).isError)
    #expect(await harness.app.uploads.count == 1)
    #expect(await harness.app.abandoned.map(\.failure) == [.limitExceeded, .limitExceeded])
}

@Test func cancelBeforeDownloadPublicationDiscardsTheStagedFile() async throws {
    let harness = Harness.make()
    let scratch = try Scratch()
    let path = scratch.path("out")
    let (_, session) = await harness.session()
    let id = try await approve(harness, try await call(harness, "ssh_download", download(session, local: path)))
    let latch = Latch()
    await harness.app.configure { $0.transferLatch = latch }
    let transfer = Task { try await call(harness, "ssh_download", download(session, local: path, approval: id)) }
    await latch.waitForArrival()
    transfer.cancel()
    await latch.release()
    #expect(try await transfer.value.isError)
    #expect(scratch.contents("out") == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.root).isEmpty)
}

@Test func windowsDrivePathsReachTheHostInTheirSFTPForm() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session(policy: .autoRun)
    let uploaded = try object(try await call(harness, "ssh_upload", [
        "session_id": session.uuidString, "remote_path": "C:\\Users\\Иван\\notes.txt", "content": "hi",
    ]))
    #expect(uploaded["remote_path"] as? String == "/C:/Users/Иван/notes.txt")
    #expect(await harness.app.uploads.first?.request.remotePath == "/C:/Users/Иван/notes.txt")
    _ = try await call(harness, "ssh_download", ["session_id": session.uuidString, "remote_path": "D:/logs/app.log"])
    #expect(await harness.app.downloads.first?.remotePath == "/D:/logs/app.log")
}

@Test func aTransferWhoseApprovalEndsUnusedIsReported() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let card = try approvalID(try await call(harness, "ssh_download", download(session)))
    let waiting = Task { try await call(harness, "ssh_download", download(session, approval: card)) }
    await eventually { await harness.executor.broker.claimedCount == 1 }
    await harness.executor.revoke(sessionID: session)

    #expect(try await waiting.value.text.contains("no longer valid"))
    #expect(await harness.app.abandoned.map(\.direction) == [.download])
}
