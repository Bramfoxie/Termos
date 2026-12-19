import Foundation
import TermosSFTP
import TermosSSH
import Testing
@testable import TermosSession

@MainActor
@Suite("Listed transfers", .timeLimit(.minutes(1)))
struct TrackedTransferTests {
    private func engine() -> SessionEngine {
        SessionEngine(transport: FakeTransport(), resolver: Fixture.resolver(), clock: TestClock())
    }

    private func request(_ direction: TransferDirection = .upload, localPath: String? = "/tmp/a.bin") -> TrackedTransferRequest {
        TrackedTransferRequest(
            id: UUID(), target: TransferTests.target, direction: direction, localPath: localPath,
            remotePath: "/srv/a.bin", size: 100,
            requester: TransferRequester(sessionName: "web", sessionStarted: Date(timeIntervalSince1970: 0)))
    }

    @Test func aListedTransferReportsItsBytesAndCanOnlyBeRemovedWhenOver() async {
        let session = engine()
        let transfers = session.transfers
        var settled: [UUID] = []
        transfers.onItemSettled = { settled.append($0.id) }
        let description = request()
        let tracked = transfers.track(description) {}
        #expect(tracked.item.id == description.id && tracked.item.requester?.sessionName == "web")
        #expect(transfers.activeCount == 1)
        tracked.started()
        #expect(tracked.item.state == .running)
        tracked.counter.advance(60)
        transfers.pause(tracked.item.id)
        transfers.remove(tracked.item.id)
        #expect(tracked.item.state == .running && transfers.items.count == 1)
        tracked.counter.advance(40)
        tracked.finish(.finished(TransferOutcome(transferredFiles: 1, transferredBytes: 100, skippedFiles: 0)))
        tracked.finish(.cancelled)
        #expect(tracked.item.progress.completedBytes == 100 && tracked.item.progress.totalBytes == 100)
        #expect(settled == [description.id] && transfers.activeCount == 0)
        guard case .finished = tracked.item.state else {
            Issue.record("state \(tracked.item.state)")
            return
        }
        transfers.remove(tracked.item.id)
        #expect(transfers.items.isEmpty)
        await session.shutdown(deadline: .seconds(2))
    }

    @Test func theAverageSpeedCountsOnlyTheTimeSpentRunning() async throws {
        let session = engine()
        let tracked = session.transfers.track(request()) {}
        tracked.counter.advance(50)
        #expect(tracked.item.averageBytesPerSecond == nil)
        tracked.started()
        try await Task.sleep(for: .milliseconds(100))
        tracked.counter.advance(50)
        tracked.finish(.finished(TransferOutcome(transferredFiles: 1, transferredBytes: 100, skippedFiles: 0)))
        let average = try #require(tracked.item.averageBytesPerSecond)
        #expect(average > 0 && average <= 1000)
        try await Task.sleep(for: .milliseconds(100))
        #expect(tracked.item.averageBytesPerSecond == average)
        await session.shutdown(deadline: .seconds(2))
    }

    @Test func cancellingAsksTheOwnerOnceAndLeavesTheEndToIt() async {
        let session = engine()
        let transfers = session.transfers
        var cancels = 0
        let tracked = transfers.track(request(.download, localPath: nil)) { cancels += 1 }
        #expect(tracked.item.name == "a.bin" && !tracked.item.hasLocalFile)
        transfers.cancel(tracked.item.id)
        transfers.cancel(tracked.item.id)
        #expect(cancels == 1 && tracked.isCancelledByUser && !tracked.item.state.isSettled)
        tracked.finish(.cancelled)
        #expect(tracked.item.state == .cancelled)
        transfers.retry(tracked.item.id)
        #expect(tracked.item.state == .cancelled)
        await session.shutdown(deadline: .seconds(2))
    }

    @Test func appNapIsKeptAwayOnlyWhileDataMoves() async {
        let session = engine()
        let transfers = session.transfers
        #expect(!transfers.keepsAppNapAway)
        let first = transfers.track(request()) {}
        let second = transfers.track(request()) {}
        #expect(transfers.keepsAppNapAway)
        first.started()
        first.finish(.cancelled)
        #expect(transfers.keepsAppNapAway)
        second.finish(.cancelled)
        #expect(!transfers.keepsAppNapAway)
        await session.shutdown(deadline: .seconds(2))
    }

    @Test func shuttingDownCancelsListedTransfers() async {
        let session = engine()
        var cancels = 0
        _ = session.transfers.track(request()) { cancels += 1 }
        await session.shutdown(deadline: .seconds(2))
        #expect(cancels == 1)
    }
}
