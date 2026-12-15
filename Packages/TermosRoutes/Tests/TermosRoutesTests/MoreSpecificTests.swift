import Darwin
import Foundation
import TermosRouteCore
@testable import TermosRoutes
import Testing

/// The memory table of the helper plus fixed entries that Termos did not add.
private struct TableWithExtras: RouteLookup {
    let base: TableLookup
    let extras: [RouteTableEntry]
    func bestMatch(_ address: IPAddress) -> RouteTableEntry? { base.bestMatch(address) }
    func exact(_ network: IPNetwork) -> RouteTableEntry? { base.exact(network) }
    func entries(_ family: IPAddress.Family) -> [RouteTableEntry] {
        MainActor.assumeIsolated { Array(base.helper.backend.entries.values) } + extras.filter { $0.network.family == family }
    }
}

@MainActor
@Suite struct MoreSpecificTests {
    let subnet = IPNetwork("10.20.0.0/16")!
    let local = LocalHelper()

    private func entry(_ cidr: String, _ interface: String, flags: Int32 = RTF_UP | RTF_STATIC) -> RouteTableEntry {
        RouteTableEntry(network: IPNetwork(cidr)!, flags: flags, gateway: nil, interfaceName: interface)
    }

    @Test func aMoreSpecificRouteElsewhereMakesTheRulePartlyApplied() async throws {
        let extras = [
            entry("10.20.5.0/24", "en0"),
            entry("10.20.6.0/24", "utun4"),
            entry("10.20.7.9/32", "en0", flags: RTF_UP | RTF_HOST | RTF_LLINFO | RTF_WASCLONED),
            entry("10.20.8.1/32", "lo0", flags: RTF_UP | RTF_HOST | RTF_LOCAL),
            entry("10.21.0.0/24", "en0"),
        ]
        let routes = RouteController(
            launcher: local, observer: SteerableNetwork(network), resolver: FixedAnswers(),
            lookup: TableWithExtras(base: TableLookup(helper: local), extras: extras), debounce: .milliseconds(5))
        let rule = RouteRule(id: UUID(), destination: .network(subnet), via: .interface(officeVPN.identity))
        routes.setRules([rule])
        await routes.turnOn(prompt: "")
        #expect(routes.statuses[rule.id] == .partlyApplied(
            [AppliedRoute(network: subnet, interfaceName: "utun4", gateway: nil)],
            unrouted: [UnroutedPart(network: IPNetwork("10.20.5.0/24")!, reason: .moreSpecificRoute, interfaceName: "en0")]))
    }

    @Test func theTableOfThisMacCanBeRead() throws {
        // Read-only. Every Mac has at least the loopback entries.
        let entries = try RouteTable.entries(.v4)
        #expect(entries.contains { $0.network == IPNetwork("127.0.0.0/8") })
        #expect(entries.allSatisfy { $0.network.family == .v4 })
    }
}
