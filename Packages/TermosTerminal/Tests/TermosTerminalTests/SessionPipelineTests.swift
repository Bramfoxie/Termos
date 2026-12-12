import Foundation
import Testing
@testable import TermosTerminal

@Suite("Session pipeline")
struct SessionPipelineTests {
    @Test("Bytes flow from IO to the terminal through the tap")
    func tapSeesOutput() async throws {
        let io = try LocalProcessIO(executable: "/bin/echo", args: ["pipeline-marker-1"])
        let counter = ByteCounter()
        let session = await MainActor.run {
            TerminalSession(io: io, byteTap: { batch in
                Task { await counter.add(batch.count) }
            })
        }
        let deadline = Date().addingTimeInterval(10)
        while await counter.total == 0, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let total = await counter.total
        let snapshot = await MainActor.run {
            let dims = session.terminalView.terminalDimensions
            return session.terminalView.visibleRowsText(0..<max(1, dims.rows)).joined()
        }
        await MainActor.run { session.stop() }
        #expect(total > 0)
        #expect(snapshot.contains("pipeline-marker-1"))
    }

    @Test("Session reports exit when the child ends")
    func exitReported() async throws {
        let io = try LocalProcessIO(executable: "/usr/bin/true", args: [])
        let session = await MainActor.run { TerminalSession(io: io) }
        let deadline = Date().addingTimeInterval(10)
        while await MainActor.run(body: { session.isRunning }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let running = await MainActor.run { session.isRunning }
        await MainActor.run { session.stop() }
        #expect(!running)
    }
}

private actor ByteCounter {
    private(set) var total = 0

    func add(_ n: Int) {
        total += n
    }
}
