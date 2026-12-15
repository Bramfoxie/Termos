import Foundation
import TermosRouteCore
@testable import TermosRoutes
import Testing

/// Answers a lookup only when the test releases it, or nil when the caller is cancelled.
final class HeldResolver: HostResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [OneAnswer<[IPAddress]?>] = []
    private(set) var calls = 0

    func resolve(_ name: String) async -> [IPAddress]? {
        let answer = OneAnswer<[IPAddress]?>()
        lock.withLock {
            calls += 1
            waiting.append(answer)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { answer.wait($0) }
        } onCancel: {
            answer.give(nil)
        }
    }

    var pending: Int { lock.withLock { waiting.count } }

    func release(_ addresses: [IPAddress]) {
        let all = lock.withLock { defer { waiting.removeAll() }; return waiting }
        all.forEach { $0.give(addresses) }
    }
}

@MainActor
@Suite struct TurnOffTests {
    let nas = IPNetwork("192.168.1.100")!
    let local = LocalHelper()
    let steer = SteerableNetwork(network)

    private func controller(resolver: any HostResolving = FixedAnswers()) -> RouteController {
        RouteController(launcher: local, observer: steer, resolver: resolver, lookup: TableLookup(helper: local), debounce: .milliseconds(5))
    }

    private func rule(_ destination: RouteRule.Destination) -> RouteRule {
        RouteRule(id: UUID(), destination: destination, via: .interface(officeVPN.identity))
    }

    private func isApplied(_ status: RuleStatus?) -> Bool {
        if case .applied = status { true } else { false }
    }

    @Test func turningOffDuringALookupLeavesNoRoute() async throws {
        let resolver = HeldResolver()
        let routes = controller(resolver: resolver)
        routes.setRules([rule(.host(id: UUID(), label: "nas", address: "nas.example.net"))])
        let on = Task { await routes.turnOn(prompt: "") }
        #expect(await waitUntil { resolver.pending == 1 })
        await routes.turnOff()
        #expect(routes.access == .off)
        #expect(try await local.list().isEmpty)
        resolver.release([IPAddress("192.168.1.100")!])
        await on.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(local.adds.isEmpty)
        #expect(local.backend.entries.isEmpty)
    }

    @Test func turningOffDuringAnAddRemovesWhatThePassAdded() async throws {
        let routes = controller()
        routes.setRules([rule(.network(nas)), rule(.network(IPNetwork("192.168.1.101")!))])
        local.beforeAnswer = { line in
            if line.hasPrefix("ADD") { Task { await routes.turnOff() } }
        }
        await routes.turnOn(prompt: "")
        local.beforeAnswer = nil
        #expect(await waitUntil { routes.access == .off })
        #expect(await waitUntil { local.backend.entries.isEmpty })
        #expect(try await local.list().isEmpty)
        #expect(local.adds.count == 1)
    }

    @Test func turningOnAgainDuringTheRemovalEndsWithTheRoutesApplied() async throws {
        let routes = controller()
        let nasRule = rule(.network(nas))
        routes.setRules([nasRule])
        await routes.turnOn(prompt: "")
        #expect(isApplied(routes.statuses[nasRule.id]))
        local.beforeAnswer = { line in
            if line.hasPrefix("DEL") || line.hasPrefix("LIST") { Task { await routes.turnOn(prompt: "") } }
        }
        await routes.turnOff()
        local.beforeAnswer = nil
        #expect(await waitUntil { routes.access == .on && isApplied(routes.statuses[nasRule.id]) })
        #expect(await waitUntil { local.backend.entries[nas] != nil })
    }

    @Test func ruleChangesDuringAPassAreAppliedAfterIt() async throws {
        let routes = controller()
        let first = rule(.network(nas))
        let second = rule(.network(IPNetwork("192.168.1.101")!))
        routes.setRules([first])
        var changed = false
        local.beforeAnswer = { line in
            if line.hasPrefix("ADD"), !changed {
                changed = true
                routes.setRules([second])
            }
        }
        await routes.turnOn(prompt: "")
        local.beforeAnswer = nil
        #expect(await waitUntil { isApplied(routes.statuses[second.id]) })
        #expect(local.backend.entries.keys.sorted() == [IPNetwork("192.168.1.101")!])
        #expect(try await local.list().map(\.network) == [IPNetwork("192.168.1.101")!])
    }

    @Test func turnOnReturnsAfterThePass() async throws {
        let routes = controller()
        let nasRule = rule(.network(nas))
        routes.setRules([nasRule])
        await routes.turnOn(prompt: "")
        #expect(isApplied(routes.statuses[nasRule.id]))
    }
}
