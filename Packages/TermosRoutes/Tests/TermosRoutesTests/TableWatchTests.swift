import Darwin
import Foundation
import TermosRouteCore
@testable import TermosRoutes
import Testing

@MainActor
@Suite struct TableWatchTests {
    let nas = IPNetwork("192.168.1.100")!
    let local = LocalHelper()
    let steer = SteerableNetwork(network)

    private func controller() -> RouteController {
        RouteController(
            launcher: local, observer: steer, resolver: FixedAnswers(), lookup: TableLookup(helper: local),
            debounce: .milliseconds(5))
    }

    private func rule() -> RouteRule {
        RouteRule(id: UUID(), destination: .network(nas), via: .interface(officeVPN.identity))
    }

    private func isApplied(_ status: RuleStatus?) -> Bool {
        if case .applied = status { true } else { false }
    }

    @Test func helperListsRoutesMissingFromTheTable() async throws {
        let routes = controller()
        let nasRule = rule()
        routes.setRules([nasRule])
        await routes.turnOn(prompt: "")
        #expect(await waitUntil { isApplied(routes.statuses[nasRule.id]) })
        try local.backend.delete(nas)
        #expect(try await local.list() == [HelperRoute(network: nas, target: .interface("utun4"), isPresent: false)])
    }

    @Test func aRouteRemovedWithoutANetworkChangeIsAddedAgain() async throws {
        let routes = controller()
        let nasRule = rule()
        routes.setRules([nasRule])
        routes.start()
        await routes.turnOn(prompt: "")
        #expect(await waitUntil { isApplied(routes.statuses[nasRule.id]) })
        try local.backend.delete(nas)
        steer.tableChanged()
        #expect(await waitUntil { local.adds.count == 2 && local.backend.entries[nas] != nil })
        #expect(await waitUntil { isApplied(routes.statuses[nasRule.id]) })
        routes.stop()
    }

    @Test func aRouteGoneAfterTheInterfaceCameBackIsAddedAgain() async throws {
        let routes = controller()
        let nasRule = rule()
        routes.setRules([nasRule])
        routes.start()
        await routes.turnOn(prompt: "")
        #expect(await waitUntil { isApplied(routes.statuses[nasRule.id]) })
        try local.backend.delete(nas)
        steer.networkChanged()
        #expect(await waitUntil { local.backend.entries[nas]?.interfaceName == "utun4" })
        #expect(await waitUntil { isApplied(routes.statuses[nasRule.id]) })
        routes.stop()
    }

    @Test func aRouteThatKeepsDisappearingIsGivenUpUntilTheNetworkChanges() async throws {
        let routes = controller()
        let nasRule = rule()
        routes.setRules([nasRule])
        routes.start()
        await routes.turnOn(prompt: "")
        #expect(await waitUntil { isApplied(routes.statuses[nasRule.id]) })
        for round in 1...RouteController.maxRepeats {
            try local.backend.delete(nas)
            steer.tableChanged()
            #expect(await waitUntil { local.adds.count == round + 1 && local.backend.entries[nas] != nil })
        }
        try local.backend.delete(nas)
        steer.tableChanged()
        #expect(await waitUntil { routes.statuses[nasRule.id] == .failed(.removedRepeatedly) })
        #expect(local.backend.entries[nas] == nil)
        #expect(local.adds.count == RouteController.maxRepeats + 1)

        steer.networkChanged()
        #expect(await waitUntil { local.backend.entries[nas] != nil })
        #expect(await waitUntil { isApplied(routes.statuses[nasRule.id]) })
        routes.stop()
    }

    @Test func tableMessagesAreFiltered() {
        func message(type: Int32, flags: Int32) -> [UInt8] {
            var header = rt_msghdr()
            header.rtm_version = UInt8(RTM_VERSION)
            header.rtm_type = UInt8(type)
            header.rtm_flags = flags
            header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size)
            return withUnsafeBytes(of: header) { Array($0) }
        }
        #expect(SystemNetworkObserver.isTableChange(message(type: RTM_DELETE, flags: RTF_UP | RTF_STATIC)))
        #expect(SystemNetworkObserver.isTableChange(message(type: RTM_ADD, flags: RTF_UP)))
        #expect(!SystemNetworkObserver.isTableChange(message(type: RTM_GET, flags: RTF_UP)))
        #expect(!SystemNetworkObserver.isTableChange(message(type: RTM_ADD, flags: RTF_UP | RTF_LLINFO | RTF_WASCLONED)))
        #expect(!SystemNetworkObserver.isTableChange([1, 2, 3]))
    }
}

struct FixedAnswers: HostResolving {
    var table: [String: [IPAddress]] = ["nas.example.net": [IPAddress("192.168.1.100")!]]
    func resolve(_ name: String) async -> [IPAddress]? { table[name] }
}
