import Foundation
import TermosRouteCore
@testable import TermosRoutes
import Testing

let officeVPN = NetworkInterface(
    name: "utun4", kind: .vpn, isPointToPoint: true,
    addresses: [InterfaceAddress(address: IPAddress("10.8.0.2")!, prefix: 24)],
    serviceID: "service-vpn", vpnID: "vpn-office", displayName: "Office VPN")
let wifi = NetworkInterface(
    name: "en0", kind: .wifi,
    addresses: [InterfaceAddress(address: IPAddress("192.168.1.20")!, prefix: 24), InterfaceAddress(address: IPAddress("2001:db8:1::20")!, prefix: 64)],
    serviceID: "service-wifi", displayName: "Wi-Fi",
    routerV4: GatewayAddress("192.168.1.1"), routerV6: GatewayAddress("fe80::1%en0"))
let network = NetworkSnapshot(interfaces: [officeVPN, wifi], physical: wifi)

private func rule(_ index: Int, _ destination: RouteRule.Destination, _ via: RouteRule.Via, enabled: Bool = true, replace: Bool = false) -> RouteRule {
    RouteRule(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(index)")!, enabled: enabled, destination: destination, via: via, replacesExisting: replace)
}

@Test func typedListsGiveOneEntryEach() {
    let entries = DestinationParser.parse("192.0.2.5, 198.51.100.0/24\n2001:db8::1  192.0.2.5;10.1.2.3/16 nope 127.0.0.1")
    #expect(entries.map(\.text) == ["192.0.2.5", "198.51.100.0/24", "2001:db8::1", "10.1.2.3/16", "nope", "127.0.0.1"])
    #expect(entries[0].result == .success(IPNetwork("192.0.2.5")!))
    #expect(entries[3].result == .failure(.hostBitsSet(suggestion: IPNetwork("10.1.0.0/16")!)))
    #expect(entries[4].result == .failure(.notAnAddress))
    #expect(entries[5].result == .failure(.forbidden(.loopback)))
    #expect(DestinationParser.parseOne("0.0.0.0/0") == .failure(.forbidden(.defaultRoute)))
    #expect(DestinationParser.parseOne("10.0.0.0/1x") == .failure(.badPrefix))
}

@Test func aVPNIsFoundByItsConfigurationAfterReconnecting() {
    let saved = officeVPN.identity
    let reconnected = NetworkInterface(name: "utun7", kind: .vpn, isPointToPoint: true,
                                       addresses: [InterfaceAddress(address: IPAddress("10.8.0.9")!, prefix: 24)],
                                       serviceID: "other-session", vpnID: "vpn-office", displayName: "Office VPN")
    #expect(InterfaceMatcher.match(saved, in: [reconnected, wifi]) == .found(reconnected))
}

@Test func aDisconnectedVPNIsMissingEvenWhenAnotherHasTheSameSubnet() {
    let other = NetworkInterface(name: "utun5", kind: .vpn, isPointToPoint: true,
                                 addresses: [InterfaceAddress(address: IPAddress("10.8.0.3")!, prefix: 24)], vpnID: "vpn-home")
    #expect(InterfaceMatcher.match(officeVPN.identity, in: [other, wifi]) == .missing)
}

@Test func aVPNWithoutIdentifiersIsFoundByItsOwnAddressAndNeverBySubnetAlone() {
    let saved = InterfaceIdentity(name: "utun4", kind: .vpn, networks: [IPNetwork("10.8.0.0/24")!], addresses: [IPAddress("10.8.0.5")!])
    let same = NetworkInterface(name: "utun6", kind: .vpn, addresses: [InterfaceAddress(address: IPAddress("10.8.0.5")!, prefix: 24)])
    let other = NetworkInterface(name: "utun8", kind: .vpn, addresses: [InterfaceAddress(address: IPAddress("10.8.0.6")!, prefix: 24)])
    #expect(InterfaceMatcher.match(saved, in: [same, other, wifi]) == .found(same))
    // The saved VPN is down and another one uses the same range: it is only offered.
    #expect(InterfaceMatcher.match(saved, in: [other, wifi]) == .unconfirmed([other]))
    let subnetOnly = InterfaceIdentity(name: "utun4", kind: .vpn, networks: [IPNetwork("10.8.0.0/24")!])
    #expect(InterfaceMatcher.match(subnetOnly, in: [same, other]) == .unconfirmed([same, other]))
    #expect(InterfaceMatcher.match(InterfaceIdentity(name: "utun4", kind: .vpn), in: [same]) == .missing)
}

@Test func aConfirmedInterfaceIsFoundThroughItsAlternateIdentity() {
    let other = NetworkInterface(name: "utun8", kind: .vpn, addresses: [InterfaceAddress(address: IPAddress("10.8.0.6")!, prefix: 24)])
    var saved = InterfaceIdentity(name: "utun4", kind: .vpn, networks: [IPNetwork("10.8.0.0/24")!], addresses: [IPAddress("10.8.0.5")!])
    saved.alternates = [other.identity]
    #expect(InterfaceMatcher.match(saved, in: [other, wifi]) == .found(other))
}

@Test func anUnconfirmedInterfaceKeepsTheRuleWaiting() {
    let other = NetworkInterface(name: "utun8", kind: .vpn, addresses: [InterfaceAddress(address: IPAddress("10.8.0.6")!, prefix: 24)])
    let saved = InterfaceIdentity(name: "utun4", kind: .vpn, networks: [IPNetwork("10.8.0.0/24")!], addresses: [IPAddress("10.8.0.5")!])
    let nas = rule(1, .network(IPNetwork("192.168.1.100")!), .interface(saved))
    let plan = RoutePlanner.plan(rules: [nas], network: NetworkSnapshot(interfaces: [other, wifi], physical: wifi), resolutions: [:])
    #expect(plan.states[nas.id] == .waitingForInterface(.unconfirmed([other])))
    #expect(plan.desired.isEmpty)
}

@Test func physicalInterfacesKeepTheirNames() {
    let saved = InterfaceIdentity(name: "en0", kind: .wifi, serviceID: "gone")
    #expect(InterfaceMatcher.match(saved, in: [officeVPN, wifi]) == .found(wifi))
    #expect(InterfaceMatcher.match(wifi.identity, in: [officeVPN, wifi]) == .found(wifi))
}

@Test func theNASGoesThroughTheVPNInterface() throws {
    let nas = rule(1, .network(IPNetwork("192.168.1.100")!), .interface(officeVPN.identity))
    let plan = RoutePlanner.plan(rules: [nas], network: network, resolutions: [:])
    let route = DesiredRoute(network: IPNetwork("192.168.1.100")!, target: .interface("utun4"), interfaceName: "utun4", replace: false, ruleID: nas.id)
    #expect(plan.desired == [route])
    #expect(plan.states[nas.id] == .routes([route]))
}

@Test func directRoutesUseTheRouterOfThePhysicalNetwork() {
    let direct = rule(1, .host(id: UUID(), label: "web", address: "web.example.com"), .direct)
    let resolutions: [String: HostResolution] = ["web.example.com": .resolved([IPAddress("203.0.113.7")!, IPAddress("2001:db8:5::7")!])]
    let plan = RoutePlanner.plan(rules: [direct], network: network, resolutions: resolutions)
    #expect(plan.desired.map(\.network.description) == ["203.0.113.7", "2001:db8:5::7"])
    #expect(plan.desired.map(\.target.description) == ["gw:192.168.1.1", "gw:fe80::1%en0"])
    #expect(plan.desired.allSatisfy { $0.interfaceName == "en0" })
}

@Test func directRoutesWaitWithoutAPhysicalNetwork() {
    let direct = rule(1, .network(IPNetwork("203.0.113.7")!), .direct)
    let plan = RoutePlanner.plan(rules: [direct], network: NetworkSnapshot(interfaces: [officeVPN], physical: nil), resolutions: [:])
    #expect(plan.states[direct.id] == .waitingForNetwork)
    #expect(plan.desired.isEmpty)
}

@Test func onlyFamiliesTheInterfaceCarriesAreRouted() {
    let both = rule(1, .host(id: UUID(), label: "nas", address: "nas.example.net"), .interface(officeVPN.identity))
    let resolutions: [String: HostResolution] = ["nas.example.net": .resolved([IPAddress("192.168.1.100")!, IPAddress("2001:db8::100")!])]
    let plan = RoutePlanner.plan(rules: [both], network: network, resolutions: resolutions)
    #expect(plan.desired.map(\.network.description) == ["192.168.1.100"])
    #expect(plan.unrouted[both.id] == [UnroutedPart(network: IPNetwork("2001:db8::100")!, reason: .familyNotCarried)])
    let v6only = rule(2, .network(IPNetwork("2001:db8::100")!), .interface(officeVPN.identity))
    #expect(RoutePlanner.plan(rules: [v6only], network: network, resolutions: [:]).states[v6only.id] == .invalid(.familyNotCarried))
}

@Test func directRoutesLeaveOutFamiliesWithoutARouter() {
    let v4Only = NetworkInterface(
        name: "en0", kind: .wifi, addresses: [InterfaceAddress(address: IPAddress("192.168.1.20")!, prefix: 24)],
        serviceID: "service-wifi", routerV4: GatewayAddress("192.168.1.1"))
    let both = rule(1, .host(id: UUID(), label: "nas", address: "nas.example.net"), .direct)
    let resolutions: [String: HostResolution] = ["nas.example.net": .resolved([IPAddress("203.0.113.7")!, IPAddress("2001:db8::7")!])]
    let plan = RoutePlanner.plan(rules: [both], network: NetworkSnapshot(interfaces: [officeVPN, v4Only], physical: v4Only), resolutions: resolutions)
    #expect(plan.desired.map(\.network.description) == ["203.0.113.7"])
    #expect(plan.unrouted[both.id] == [UnroutedPart(network: IPNetwork("2001:db8::7")!, reason: .noRouter)])
}

@Test func aRuleWithUnroutedAddressesIsPartlyApplied() {
    let both = rule(1, .host(id: UUID(), label: "nas", address: "nas.example.net"), .interface(officeVPN.identity))
    let resolutions: [String: HostResolution] = ["nas.example.net": .resolved([IPAddress("192.168.1.100")!, IPAddress("2001:db8::100")!])]
    let plan = RoutePlanner.plan(rules: [both], network: network, resolutions: resolutions)
    let routed = IPNetwork("192.168.1.100")!
    let status = RouteController.statuses(rules: [both], plan: plan, access: .on, outcomes: [routed: .added]) { _ in "en0" }
    #expect(status[both.id] == .partlyApplied(
        [AppliedRoute(network: routed, interfaceName: "utun4", gateway: nil)],
        unrouted: [UnroutedPart(network: IPNetwork("2001:db8::100")!, reason: .familyNotCarried, interfaceName: "en0")]))
}

@Test func hostNamesWaitForTheirLookup() {
    let host = rule(1, .host(id: UUID(), label: "nas", address: "NAS.example.net"), .direct)
    #expect(RoutePlanner.hostNames(in: [host]) == ["nas.example.net"])
    #expect(RoutePlanner.plan(rules: [host], network: network, resolutions: [:]).states[host.id] == .resolving)
    #expect(RoutePlanner.plan(rules: [host], network: network, resolutions: ["nas.example.net": .failed]).states[host.id]
        == .invalid(.unresolvable("NAS.example.net")))
    let literal = rule(2, .host(id: UUID(), label: "nas", address: "192.168.1.100"), .direct)
    #expect(RoutePlanner.hostNames(in: [literal]).isEmpty)
    let loopback = rule(3, .host(id: UUID(), label: "local", address: "127.0.0.1"), .direct)
    #expect(RoutePlanner.plan(rules: [loopback], network: network, resolutions: [:]).states[loopback.id] == .invalid(.forbidden(.loopback)))
}

@Test func theSecondRuleForADestinationIsNotApplied() {
    let first = rule(1, .network(IPNetwork("192.168.1.100")!), .interface(officeVPN.identity))
    let second = rule(2, .network(IPNetwork("192.168.1.100")!), .direct)
    let same = rule(3, .network(IPNetwork("192.168.1.100")!), .interface(officeVPN.identity))
    let plan = RoutePlanner.plan(rules: [first, second, same], network: network, resolutions: [:])
    #expect(plan.states[second.id] == .duplicate(of: first.id))
    #expect(plan.desired.count == 1)
    if case .routes = plan.states[same.id] {} else { Issue.record("a rule with the same target is applied") }
    #expect(RoutePlanner.conflictingRule(networks: [IPNetwork("192.168.1.100")!], via: .direct, excluding: nil, among: [first], resolutions: [:]) == first.id)
    #expect(RoutePlanner.conflictingRule(networks: [IPNetwork("192.168.1.100")!], via: .interface(officeVPN.identity), excluding: nil, among: [first], resolutions: [:]) == nil)
    #expect(RoutePlanner.conflictingRule(networks: [IPNetwork("192.168.1.100")!], via: .direct, excluding: first.id, among: [first], resolutions: [:]) == nil)
}

@Test func disabledRulesAreOffAndAMissingVPNWaits() {
    let off = rule(1, .network(IPNetwork("192.0.2.1")!), .direct, enabled: false)
    let waiting = rule(2, .network(IPNetwork("192.0.2.2")!), .interface(InterfaceIdentity(name: "utun9", kind: .vpn, vpnID: "gone")))
    let plan = RoutePlanner.plan(rules: [off, waiting], network: network, resolutions: [:])
    #expect(plan.states[off.id] == .off)
    #expect(plan.states[waiting.id] == .waitingForInterface(.missing))
}

@Test func changesRemoveStaleRoutesAndAddMissingOnes() {
    let id = UUID()
    let keep = DesiredRoute(network: IPNetwork("192.0.2.1")!, target: .interface("utun4"), interfaceName: "utun4", replace: false, ruleID: id)
    let moved = DesiredRoute(network: IPNetwork("192.0.2.2")!, target: .interface("utun7"), interfaceName: "utun7", replace: false, ruleID: id)
    let fresh = DesiredRoute(network: IPNetwork("192.0.2.3")!, target: .interface("utun4"), interfaceName: "utun4", replace: false, ruleID: id)
    let owned = [
        HelperRoute(network: IPNetwork("192.0.2.1")!, target: .interface("utun4")),
        HelperRoute(network: IPNetwork("192.0.2.2")!, target: .interface("utun4")),
        HelperRoute(network: IPNetwork("192.0.2.9")!, target: .interface("utun4")),
    ]
    let changes = RoutePlanner.changes(desired: [keep, moved, fresh], owned: owned)
    #expect(changes.remove == [IPNetwork("192.0.2.2")!, IPNetwork("192.0.2.9")!])
    #expect(changes.add == [moved, fresh])
}

@Test func statusesFollowAccessAndOutcomes() {
    let nas = rule(1, .network(IPNetwork("192.168.1.100")!), .interface(officeVPN.identity))
    let plan = RoutePlanner.plan(rules: [nas], network: network, resolutions: [:])
    let network = IPNetwork("192.168.1.100")!
    #expect(RouteController.statuses(rules: [nas], plan: plan, access: .off, outcomes: [:])[nas.id] == .inactive)
    #expect(RouteController.statuses(rules: [nas], plan: plan, access: .on, outcomes: [:])[nas.id] == .working)
    #expect(RouteController.statuses(rules: [nas], plan: plan, access: .on, outcomes: [network: .added])[nas.id]
        == .applied([AppliedRoute(network: network, interfaceName: "utun4", gateway: nil)]))
    #expect(RouteController.statuses(rules: [nas], plan: plan, access: .on, outcomes: [network: .conflict(.interface("en0"), replaceable: true)])[nas.id]
        == .conflict(.interface("en0"), replaceable: true))
    #expect(RouteController.statuses(rules: [nas], plan: plan, access: .on, outcomes: [network: .elsewhere("en0")])[nas.id]
        == .failed(.trafficElsewhere(actual: "en0")))
}

@Test func vpnNamesAreReadFromScutil() {
    let list = """
    Available network connection services in the current set (*=enabled):
    * (Connected)      A3BCF549-932C-4EC4-A786-E8742D9AA06C VPN (com.example.vpn) "Office \\"VPN\\""      [VPN:com.example.vpn]
    * (Disconnected)   B3BCF549-932C-4EC4-A786-E8742D9AA06C VPN (com.example.vpn) "Home"                 [VPN:com.example.vpn]
    """
    let parsed = VPNDirectory.parseList(list)
    #expect(parsed.count == 1)
    #expect(parsed.first?.id == "A3BCF549-932C-4EC4-A786-E8742D9AA06C")
    #expect(parsed.first?.name == "Office \\\"VPN\\\"")
    let status = """
    Connected
    Extended Status <dictionary> {
      IPv4 : <dictionary> {
        InterfaceName : utun4
      }
    }
    """
    #expect(VPNDirectory.parseInterface(status) == "utun4")
    #expect(VPNDirectory.parseInterface("InterfaceName : utun4; rm") == nil)
}

@Test func interfaceKindsFollowNamesAndHardware() {
    #expect(SystemNetworkObserver.kind(name: "utun4", hardware: nil, isVPN: false) == .vpn)
    #expect(SystemNetworkObserver.kind(name: "en0", hardware: "AirPort", isVPN: false) == .wifi)
    #expect(SystemNetworkObserver.kind(name: "en5", hardware: "Ethernet", isVPN: false) == .ethernet)
    #expect(SystemNetworkObserver.kind(name: "bridge0", hardware: "Bridge", isVPN: false) == .other)
}
