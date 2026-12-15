import Foundation
import TermosRouteCore
@testable import TermosRoutes
import Testing

/// Gives the next answer of its list on each call, then repeats the last one.
final class ScriptedResolver: HostResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [[IPAddress]?]
    private(set) var calls = 0

    init(_ answers: [[IPAddress]?]) { self.answers = answers }

    func resolve(_ name: String) async -> [IPAddress]? {
        lock.withLock {
            calls += 1
            return answers.count > 1 ? answers.removeFirst() : answers[0]
        }
    }
}

@MainActor
@Suite struct ResolutionTests {
    let first = IPAddress("192.168.1.100")!
    let second = IPAddress("192.168.1.101")!
    let local = LocalHelper()
    let steer = SteerableNetwork(network)
    let nasRule = RouteRule(id: UUID(), destination: .host(id: UUID(), label: "nas", address: "nas.example.net"), via: .interface(officeVPN.identity))

    private func controller(_ resolver: ScriptedResolver) -> RouteController {
        RouteController(
            launcher: local, observer: steer, resolver: resolver, lookup: TableLookup(helper: local),
            debounce: .milliseconds(5), lateResolve: .milliseconds(100))
    }

    @Test func aFailedLookupIsTriedAgainInTheNextPass() async throws {
        let resolver = ScriptedResolver([nil, [first]])
        let routes = controller(resolver)
        routes.setRules([nasRule])
        routes.start()
        await routes.turnOn(prompt: "")
        #expect(routes.statuses[nasRule.id] == .failed(.problem(.unresolvable("nas.example.net"))))
        steer.tableChanged()
        #expect(await waitUntil { local.backend.entries[IPNetwork(host: first)] != nil })
        #expect(resolver.calls == 2)
        routes.stop()
    }

    @Test func turningOnAgainLooksNamesUpAgain() async throws {
        let resolver = ScriptedResolver([[first], [second]])
        let routes = controller(resolver)
        routes.setRules([nasRule])
        await routes.turnOn(prompt: "")
        await routes.turnOff()
        await routes.turnOn(prompt: "")
        #expect(resolver.calls == 2)
        #expect(local.backend.entries.keys.sorted() == [IPNetwork(host: second)])
    }

    @Test func namesAreLookedUpOnceMoreAfterANetworkChange() async throws {
        let resolver = ScriptedResolver([[first], [first], [second]])
        let routes = controller(resolver)
        routes.setRules([nasRule])
        routes.start()
        await routes.turnOn(prompt: "")
        steer.networkChanged()
        #expect(await waitUntil { resolver.calls == 2 })
        #expect(await waitUntil { resolver.calls == 3 })
        #expect(await waitUntil { local.backend.entries.keys.sorted() == [IPNetwork(host: second)] })
        routes.stop()
    }

    @Test func dnsSettingsAreWatched() {
        #expect(SystemNetworkObserver.watchedKeys.contains("State:/Network/Global/DNS"))
        #expect(SystemNetworkObserver.watchedPatterns.contains("State:/Network/Service/[^/]+/DNS"))
    }
}
