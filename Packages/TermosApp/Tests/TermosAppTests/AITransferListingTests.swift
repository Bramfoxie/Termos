import Foundation
import TermosAI
import TermosSession
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Agent transfers in the transfers list", .removesDefaultsSuites, .serialized)
struct AITransferListingTests {
    private func connected() async throws -> (AIRig, UUID, HostSnapshot) {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .neverConfirm)
        let session = try await rig.connect(host)
        return (rig, session, host)
    }

    private func upload(_ rig: AIRig, _ session: UUID, from source: URL) -> Task<AIMCPClient.ToolResult, any Error> {
        let client = rig.client
        return Task {
            try await client.call("ssh_upload", [
                "session_id": session.uuidString, "remote_path": "/home/tester/up.bin", "local_path": source.path,
            ])
        }
    }

    @Test func bothDirectionsAreListedWithTheSessionAndTheirBytes() async throws {
        let (rig, session, _) = try await connected()
        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("up.bin")
        try Data(repeating: 1, count: 100_000).write(to: source)
        rig.transport.sftp.setFile("/home/tester/remote.txt", Data("from the host".utf8))
        _ = try await upload(rig, session, from: source).value
        _ = try await rig.client.call("ssh_download", [
            "session_id": session.uuidString, "remote_path": "/home/tester/remote.txt",
            "local_path": directory.appendingPathComponent("down.txt").path,
        ])
        _ = try await rig.client.call("ssh_download", [
            "session_id": session.uuidString, "remote_path": "/home/tester/remote.txt",
        ])
        let items = rig.environment.transfers.items
        try #require(items.count == 3, "\(items.map(\.name))")
        #expect(items.allSatisfy { $0.requester?.sessionName == "web" })
        #expect(items.map(\.direction) == [.upload, .download, .download])
        #expect(items.map(\.hasLocalFile) == [true, true, false])
        #expect(items.map(\.progress.completedBytes) == [100_000, 13, 13])
        #expect(items.map(\.progress.totalBytes) == [100_000, 13, 13])
        #expect(items[0].localPath?.hasSuffix("/up.bin") == true)
        #expect(items[1].localPath?.hasSuffix("/down.txt") == true && items[2].localPath == nil)
        #expect(items.map(\.serverPath) == ["/home/tester/up.bin", "/home/tester/remote.txt", "/home/tester/remote.txt"])
        let english = Localizer(language: .english)
        let full = TransferRowText(items[0], hostName: nil, localizer: english, now: Date(), full: true)
        #expect(full.detail.contains("took") && full.detail.contains("avg"), "\(full.detail)")
        let compact = TransferRowText(items[0], hostName: "web", localizer: english, now: Date())
        #expect(compact.detail.contains("agent") && !compact.detail.contains("avg"), "\(compact.detail)")
        for (item, size) in zip(items, [100_000, 13, 13] as [UInt64]) {
            guard case .finished(let outcome) = item.state else {
                Issue.record("\(item.name): \(item.state)")
                continue
            }
            #expect(outcome.transferredBytes == size, "\(item.name)")
        }
        await rig.stop()
    }

    @Test func cancellingInTheAppTellsTheAgentAndPublishesNothing() async throws {
        let (rig, session, _) = try await connected()
        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("up.bin")
        try Data(repeating: 1, count: 8_000_000).write(to: source)
        rig.transport.sftp.dataDelay = .milliseconds(50)
        let call = upload(rig, session, from: source)
        let transfers = rig.environment.transfers
        try #require(await eventually { (transfers.items.first?.progress.completedBytes ?? 0) > 0 })
        let item = try #require(transfers.items.first)
        transfers.engine.cancel(item.id)
        let result = try await call.value
        #expect(result.isError && result.text == "The user cancelled the transfer in the app.", "\(result.text)")
        #expect(item.state == .cancelled)
        let text = TransferRowText(item, hostName: nil, localizer: Localizer(language: .english), now: Date(), full: true)
        #expect(text.history?.contains("of") == true && text.history?.contains("%") == true, "\(text.history ?? "nil")")
        #expect(rig.transport.sftp.data("/home/tester/up.bin") == nil)
        #expect(!rig.transport.sftp.allPaths(under: "/home/tester").contains { $0.hasSuffix(".sftp-part") })
        #expect(await eventually {
            rig.center.activity.entries.contains { $0.action == .upload && $0.result == .failed(.cancelledByUser) }
        })
        await rig.stop()
    }

    @Test func aRunningTransferReportsItsProgressToTheAgent() async throws {
        let (rig, session, _) = try await connected()
        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("up.bin")
        try Data(repeating: 1, count: 8_000_000).write(to: source)
        rig.transport.sftp.dataDelay = .milliseconds(100)
        let call = upload(rig, session, from: source)
        let transfers = rig.environment.transfers
        let registry = rig.center.sessions
        try #require(await eventually { (transfers.items.first?.progress.completedBytes ?? 0) > 0 })
        let id = try #require(transfers.items.first?.id)
        let progress = try #require(await registry.progress(of: id))
        #expect(progress.bytesDone > 0 && progress.bytesTotal == 8_000_000, "\(progress)")
        #expect((progress.averageBytesPerSecond ?? 0) > 0, "\(progress)")
        _ = try await call.value
        #expect(await registry.progress(of: id)?.bytesDone == 8_000_000)
        #expect(await registry.progress(of: UUID()) == nil)
        await rig.stop()
    }

    @Test func aTransferStoppedByAChangedHostSaysSo() async throws {
        let (rig, session, host) = try await connected()
        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("up.bin")
        try Data(repeating: 1, count: 8_000_000).write(to: source)
        rig.transport.sftp.dataDelay = .milliseconds(50)
        let call = upload(rig, session, from: source)
        let transfers = rig.environment.transfers
        try #require(await eventually { (transfers.items.first?.progress.completedBytes ?? 0) > 0 })
        try await rig.edit(host) { $0.aiConfirmation = .alwaysConfirm }
        #expect(try await call.value.isError)
        #expect(transfers.items.first?.state == .failed(.stopped(.accessChanged)), "\(String(describing: transfers.items.first?.state))")
        await rig.stop()
    }
}
