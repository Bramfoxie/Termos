import Darwin
import Foundation
import TermosRouteCore
@testable import TermosRoutes
import Testing

private struct FixedNetwork: NetworkObserving {
    let value: NetworkSnapshot
    func snapshot() async -> NetworkSnapshot { value }
    func changes() -> AsyncStream<Void> { AsyncStream { _ in } }
}

private struct FixedResolver: HostResolving {
    let table: [String: [IPAddress]]
    func resolve(_ name: String) async -> [IPAddress]? { table[name] }
}

/// The table answers as if every route went where it was asked to, except `elsewhere`.
private struct FakeLookup: RouteLookup {
    var elsewhere: [IPAddress: String] = [:]
    func bestMatch(_ address: IPAddress) -> RouteTableEntry? {
        let name = elsewhere[address] ?? (address.description.hasPrefix("203.") ? "en0" : "utun4")
        return RouteTableEntry(network: IPNetwork(host: address), flags: RTF_UP, gateway: nil, interfaceName: name)
    }
    func exact(_ network: IPNetwork) -> RouteTableEntry? { nil }
}

private final class CountingLauncher: RouteHelperLaunching, @unchecked Sendable {
    let inner: any RouteHelperLaunching
    private(set) var launches = 0
    private(set) var last: (any RouteHelperConnecting)?
    init(_ inner: any RouteHelperLaunching) { self.inner = inner }
    func launch(prompt: String) async throws(RouteLaunchError) -> any RouteHelperConnecting {
        launches += 1
        let connection = try await inner.launch(prompt: prompt)
        last = connection
        return connection
    }
}

private struct CancelledLauncher: RouteHelperLaunching {
    func launch(prompt: String) async throws(RouteLaunchError) -> any RouteHelperConnecting { throw .cancelled }
}

@MainActor
@Suite(.serialized) struct RouteControllerTests {
    let journal = FileManager.default.temporaryDirectory.appendingPathComponent("termos-routes-controller-\(UUID().uuidString)")

    private func launcher(seeds: [String] = []) -> CountingLauncher {
        CountingLauncher(ProcessHelperLauncher(executable: HelperProcessTests.fake, arguments: ["serve", journal.path] + seeds))
    }

    private func controller(_ launcher: any RouteHelperLaunching, lookup: FakeLookup = FakeLookup()) -> RouteController {
        RouteController(
            launcher: launcher, observer: FixedNetwork(value: network),
            resolver: FixedResolver(table: ["nas.example.net": [IPAddress("192.168.1.100")!]]),
            lookup: lookup, debounce: .milliseconds(10))
    }

    private func journalLines() -> [String] {
        ((try? String(contentsOf: journal, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func rulesAreAppliedAfterTurningOnAndWithdrawnWhenTurnedOff() async throws {
        let launcher = launcher()
        let routes = controller(launcher)
        let nas = RouteRule(id: UUID(), destination: .host(id: UUID(), label: "nas", address: "nas.example.net"), via: .interface(officeVPN.identity))
        let direct = RouteRule(id: UUID(), destination: .network(IPNetwork("203.0.113.0/24")!), via: .direct)
        routes.setRules([nas, direct])
        #expect(routes.statuses[nas.id] == .inactive)
        await routes.turnOn(prompt: "test")
        #expect(routes.access == .on)
        #expect(routes.statuses[nas.id] == .applied([AppliedRoute(network: IPNetwork("192.168.1.100")!, interfaceName: "utun4", gateway: nil)]))
        #expect(routes.statuses[direct.id] == .applied([AppliedRoute(network: IPNetwork("203.0.113.0/24")!, interfaceName: "en0", gateway: GatewayAddress("192.168.1.1"))]))
        #expect(journalLines() == ["ADD 192.168.1.100/32 if:utun4", "ADD 203.0.113.0/24 gw:192.168.1.1"])

        await routes.turnOff()
        #expect(routes.statuses[nas.id] == .inactive)
        #expect(journalLines().suffix(2).sorted() == ["DEL 192.168.1.100/32", "DEL 203.0.113.0/24"])
        await routes.turnOn(prompt: "test")
        #expect(launcher.launches == 1)
        #expect(routes.access == .on)
    }

    @Test func aForeignRouteIsAConflictUntilReplacingIsAllowed() async throws {
        let routes = controller(launcher(seeds: ["192.168.1.100/32=if:en0"]))
        var nas = RouteRule(id: UUID(), destination: .network(IPNetwork("192.168.1.100")!), via: .interface(officeVPN.identity))
        routes.setRules([nas])
        await routes.turnOn(prompt: "test")
        #expect(routes.statuses[nas.id] == .conflict(.interface("en0"), replaceable: true))
        nas = RouteRule(id: nas.id, destination: nas.destination, via: nas.via, replacesExisting: true)
        routes.setRules([nas])
        try await waitFor { if case .applied = routes.statuses[nas.id] { true } else { false } }
        await routes.turnOff()
        #expect(journalLines().suffix(2) == ["DEL 192.168.1.100/32", "ADD 192.168.1.100/32 if:en0"])
    }

    @Test func trafficThatGoesElsewhereIsAFailure() async throws {
        let routes = controller(launcher(), lookup: FakeLookup(elsewhere: [IPAddress("192.168.1.100")!: "en0"]))
        let nas = RouteRule(id: UUID(), destination: .network(IPNetwork("192.168.1.100")!), via: .interface(officeVPN.identity))
        routes.setRules([nas])
        await routes.turnOn(prompt: "test")
        #expect(routes.statuses[nas.id] == .failed(.trafficElsewhere(actual: "en0")))
    }

    @Test func cancellingThePasswordDialogLeavesRoutesOff() async {
        let routes = controller(CancelledLauncher())
        await routes.turnOn(prompt: "test")
        #expect(routes.access == .off)
    }

    @Test func aDeadHelperEndsAccess() async throws {
        let launcher = launcher()
        let routes = controller(launcher)
        let nas = RouteRule(id: UUID(), destination: .network(IPNetwork("192.168.1.100")!), via: .interface(officeVPN.identity))
        routes.setRules([nas])
        await routes.turnOn(prompt: "test")
        let pid = try #require((launcher.last as? HelperConnection)?.helperPID)
        kill(pid, SIGTERM)
        try await waitFor { routes.access == .ended }
        #expect(routes.statuses[nas.id] == .inactive)
        #expect(journalLines().suffix(2) == ["DEL 192.168.1.100/32", "END signal(15)"])
    }
}
