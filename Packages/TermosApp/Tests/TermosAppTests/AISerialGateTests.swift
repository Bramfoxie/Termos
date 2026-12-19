import Foundation
import TermosAI
import Testing

@testable import TermosApp

@MainActor
@Suite("AI command gate", .removesDefaultsSuites)
struct AISerialGateTests {
    private final class Order {
        var turns: [String] = []
    }

    private struct DiscardingSink: AIOutputSink {
        func write(_ chunk: Data) {}
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledWaiterLeavesAtOnceAndTheOthersKeepTheirOrder() async {
        let gate = AISerialGate()
        let order = Order()
        #expect(await gate.acquire())
        var waiting: [Task<Bool, Never>] = []
        for name in ["first", "cancelled", "third", "fourth"] {
            waiting.append(Task {
                guard await gate.acquire() else { return false }
                order.turns.append(name)
                gate.release()
                return true
            })
            #expect(await eventually { gate.waitingCount == waiting.count })
        }

        waiting[1].cancel()
        #expect(await waiting[1].value == false)
        #expect(gate.waitingCount == 3)
        #expect(order.turns.isEmpty)

        gate.release()
        for task in waiting { _ = await task.value }
        #expect(order.turns == ["first", "third", "fourth"])
        #expect(await gate.acquire())
    }

    @Test(.timeLimit(.minutes(1)))
    func aTaskCancelledBeforeItWaitsDoesNotJoinTheQueue() async {
        let gate = AISerialGate()
        #expect(await gate.acquire())

        let task = Task { await gate.acquire() }
        task.cancel()

        #expect(await task.value == false)
        #expect(gate.waitingCount == 0)
        gate.release()
        #expect(await gate.acquire())
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledCommandReturnsWhileTheOneAheadStillRuns() async throws {
        let rig = try await AIRig.make()
        let held = FakeExecStream(hold: true)
        rig.transport.execHandler.set { _ in held }
        let session = try await rig.connect(try await rig.host("web"))
        let sessions = rig.center.sessions
        let watch = try #require(sessions.session(session))
        let revision = try #require(await sessions.authority(for: session)).revision
        func run(_ command: String) -> Task<AIRunOutcome, Never> {
            Task {
                await sessions.run(AIRunRequest(sessionID: session, command: command, revision: revision)) { _ in
                    DiscardingSink()
                }
            }
        }

        let running = run("sleep 600")
        #expect(await eventually { watch.isRunning })
        let queued = run("rm -rf /srv/app")
        #expect(await eventually { watch.gate.waitingCount == 1 })
        queued.cancel()

        #expect(await queued.value == .failed(.cancelled))
        #expect(watch.isRunning)
        #expect(watch.transcript.map(\.text) == ["sleep 600"])
        held.release()
        _ = await running.value
        await rig.stop()
    }
}
