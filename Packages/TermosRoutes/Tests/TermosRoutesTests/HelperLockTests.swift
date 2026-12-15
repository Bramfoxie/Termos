import Foundation
import TermosRouteCore
@testable import TermosRoutes
import Testing

@MainActor
@Suite struct HelperLockTests {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("termos-routes-\(UUID().uuidString).lock")

    @Test func aLockFileHasOneHolder() {
        defer { try? FileManager.default.removeItem(at: file) }
        let first = FileRouteLock(url: file)
        let second = FileRouteLock(url: file)
        #expect(first.acquire())
        #expect(first.acquire())
        #expect(!second.acquire())
        first.release()
        #expect(second.acquire())
        second.release()
    }

    @Test func onlyOneInstanceHoldsAHelperUntilItsHelperEnds() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let firstHelper = LocalHelper()
        let secondHelper = LocalHelper()
        let first = RouteController(
            launcher: firstHelper, observer: SteerableNetwork(network), resolver: FixedAnswers(),
            lookup: TableLookup(helper: firstHelper), lock: FileRouteLock(url: file))
        let second = RouteController(
            launcher: secondHelper, observer: SteerableNetwork(network), resolver: FixedAnswers(),
            lookup: TableLookup(helper: secondHelper), lock: FileRouteLock(url: file))
        await first.turnOn(prompt: "")
        #expect(first.access == .on)
        await second.turnOn(prompt: "")
        #expect(second.access == .unavailable(.heldByAnotherInstance))
        await first.turnOff()
        await second.turnOn(prompt: "")
        #expect(second.access == .unavailable(.heldByAnotherInstance))
        firstHelper.close()
        let probe = FileRouteLock(url: file)
        #expect(await waitUntil { probe.acquire() })
        probe.release()
        await second.turnOn(prompt: "")
        #expect(second.access == .on)
    }
}
