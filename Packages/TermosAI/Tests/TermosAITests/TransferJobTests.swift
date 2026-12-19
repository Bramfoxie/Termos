import Foundation
import Testing

@testable import TermosAI

/// A harness whose hosts run local file transfers without asking, with one large enough file.
private struct Jobs {
    let harness: Harness
    let host: AIHost
    let session: UUID
    let root: URL
    let latch = Latch()

    init(configuration: AIToolExecutor.Configuration = AIToolExecutor.Configuration()) async throws {
        harness = Harness.make(configuration: configuration)
        (host, session) = await harness.session(policy: .autoRun)
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("disk".utf8).write(to: root.appendingPathComponent("source"))
        let latch = latch
        await harness.app.configure {
            $0.autoRunTransfersLocalFiles = true
            $0.transferLatch = latch
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func upload() -> Task<AIToolResult, any Error> {
        let harness = harness, session = session, source = root.appendingPathComponent("source").path
        return Task {
            try await call(harness, "ssh_upload", [
                "session_id": session.uuidString, "remote_path": "/tmp/up", "local_path": source,
            ])
        }
    }

    /// Lets the wait of a pending call run out.
    func passTheWait() async {
        await harness.clock.waitForSleepers()
        harness.clock.advance(by: .seconds(30))
    }

    func status(_ id: String, wait: Int = 0) async throws -> AIToolResult {
        try await call(harness, "ssh_transfer_status", ["transfer_id": id, "wait_seconds": wait])
    }

    func startedUpload() async throws -> String {
        let pending = upload()
        await passTheWait()
        return try #require(try object(try await pending.value)["transfer_id"] as? String)
    }
}

@Suite("Transfer jobs", .timeLimit(.minutes(1)))
struct TransferJobTests {
    @Test func aLongUploadReturnsARunningJobAndLaterItsResult() async throws {
        let jobs = try await Jobs()
        defer { jobs.remove() }
        await jobs.harness.app.configure {
            $0.transferProgress = AITransferProgress(
                bytesDone: 2, bytesTotal: 4, bytesPerSecond: 1, averageBytesPerSecond: 1, secondsLeft: 2)
        }
        let pending = jobs.upload()
        await jobs.passTheWait()
        let first = try await pending.value
        let running = try object(first)
        #expect(!first.isError && running["status"] as? String == "running", "\(first.text)")
        #expect(running["direction"] as? String == "upload" && running["bytes_done"] as? Int == 2)
        #expect(running["bytes_total"] as? Int == 4 && running["seconds_left"] as? Int == 2)
        let id = try #require(running["transfer_id"] as? String)
        #expect(await jobs.harness.app.uploads.isEmpty)
        let later = try object(try await jobs.status(id))
        #expect(later["status"] as? String == "running")

        await jobs.latch.release()
        let done = try await jobs.status(id, wait: 30)
        let bytes = try object(done)["bytes"] as? Int
        #expect(!done.isError && bytes == 4, "\(done.text)")
        let again = try await jobs.status(id)
        #expect(again == done)
        #expect(await jobs.harness.app.uploads.first?.data == Data("disk".utf8))
        #expect(await jobs.harness.app.uploads.first?.request.id.uuidString == id)
    }

    @Test func aLongDownloadIsSavedAfterTheCallReturned() async throws {
        let jobs = try await Jobs()
        defer { jobs.remove() }
        let destination = AILocalPaths.realPath(jobs.root.path)! + "/out"
        let harness = jobs.harness, session = jobs.session
        let pending = Task {
            try await call(harness, "ssh_download", [
                "session_id": session.uuidString, "remote_path": "/tmp/x", "local_path": destination,
            ])
        }
        await jobs.passTheWait()
        let id = try #require(try object(try await pending.value)["transfer_id"] as? String)
        #expect(!FileManager.default.fileExists(atPath: destination))
        await jobs.latch.release()
        let done = try await jobs.status(id, wait: 30)
        let saved = try object(done)["saved_to"] as? String
        #expect(saved == destination, "\(done.text)")
        #expect(FileManager.default.contents(atPath: destination) == Data("hello".utf8))
        #expect(await jobs.harness.app.saves.map(\.id.uuidString) == [id])
    }

    @Test func theAgentCanCancelARunningJob() async throws {
        let jobs = try await Jobs()
        defer { jobs.remove() }
        let id = try await jobs.startedUpload()
        let harness = jobs.harness
        let cancel = Task { try await call(harness, "ssh_transfer_cancel", ["transfer_id": id]) }
        // The fake notices the cancel once the latch lets it go on.
        try await Task.sleep(for: .milliseconds(100))
        await jobs.latch.release()
        let cancelled = try await cancel.value
        let status = try object(cancelled)["status"] as? String
        #expect(!cancelled.isError && status == "cancelled", "\(cancelled.text)")
        #expect(await jobs.harness.app.uploads.isEmpty)
        #expect(try await jobs.status(id).isError)
    }

    @Test func aHostHiddenFromAIHidesItsTransfers() async throws {
        let jobs = try await Jobs()
        defer { jobs.remove() }
        let id = try await jobs.startedUpload()
        let hostID = jobs.host.id
        await jobs.harness.app.configure { $0.expose(hostID, false) }
        for name in ["ssh_transfer_status", "ssh_transfer_cancel"] {
            let result = try await call(jobs.harness, name, ["transfer_id": id])
            #expect(result.isError && result.text == "transfer not found", "\(result.text)")
        }
        await jobs.latch.release()
    }

    @Test func anUnknownTransferIsNotFound() async throws {
        let jobs = try await Jobs()
        defer { jobs.remove() }
        let result = try await jobs.status(UUID().uuidString)
        #expect(result.isError && result.text == "transfer not found")
    }

    @Test func aSessionRunsOnlySoManyTransfersAtOnce() async throws {
        let jobs = try await Jobs()
        defer { jobs.remove() }
        for _ in 0..<AITransferJobs.maxRunningPerSession { _ = try await jobs.startedUpload() }
        let refused = try await jobs.upload().value
        #expect(refused.isError && refused.text.contains("Too many transfers"), "\(refused.text)")
        #expect(await jobs.harness.app.abandoned.map(\.failure) == [.limitExceeded])
        await jobs.latch.release()
    }

    @Test func shuttingDownStopsRunningJobs() async throws {
        let jobs = try await Jobs()
        defer { jobs.remove() }
        _ = try await jobs.startedUpload()
        let executor = jobs.harness.executor
        let shutdown = Task { await executor.shutdown() }
        try await Task.sleep(for: .milliseconds(100))
        await jobs.latch.release()
        await shutdown.value
        #expect(await jobs.harness.app.uploads.isEmpty)
    }
}
