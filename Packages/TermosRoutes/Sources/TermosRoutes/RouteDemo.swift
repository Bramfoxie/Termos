#if DEBUG
import Foundation
import TermosRouteCore

/// Made-up interfaces and an in-process helper for screenshots and previews of isolated runs.
/// Nothing here touches the routing table of the Mac. Debug builds only.
public enum RouteDemo {
    public static let officeVPN = NetworkInterface(
        name: "utun4", kind: .vpn, isPointToPoint: true,
        addresses: [InterfaceAddress(address: IPAddress("10.8.0.2")!, prefix: 24)],
        serviceID: "DEMO-SERVICE-OFFICE", vpnID: "DEMO-VPN-OFFICE", displayName: "Office VPN")
    public static let homeVPN = NetworkInterface(
        name: "utun6", kind: .vpn, isPointToPoint: true,
        addresses: [InterfaceAddress(address: IPAddress("10.66.0.4")!, prefix: 16)],
        serviceID: "DEMO-SERVICE-HOME", vpnID: "DEMO-VPN-HOME", displayName: "Home Lab")
    public static let wifi = NetworkInterface(
        name: "en0", kind: .wifi,
        addresses: [InterfaceAddress(address: IPAddress("192.168.50.20")!, prefix: 24)],
        serviceID: "DEMO-SERVICE-WIFI", displayName: "Wi-Fi", routerV4: GatewayAddress("192.168.50.1"))
    /// A VPN that is saved in a rule but not connected.
    public static let travelVPN = InterfaceIdentity(name: "utun9", kind: .vpn, vpnID: "DEMO-VPN-TRAVEL", displayName: "Travel VPN")
    /// A static route that Termos did not add, so one rule shows a conflict.
    public static let foreignNetwork = IPNetwork("172.20.0.0/16")!

    @MainActor
    public static func controller() -> RouteController {
        let table = DemoTable(foreign: [foreignNetwork: .interface("en0")])
        return RouteController(
            launcher: DemoLauncher(table: table),
            observer: DemoNetwork(),
            resolver: DemoResolver(),
            lookup: DemoLookup(table: table),
            debounce: .milliseconds(50))
    }
}

final class DemoTable: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [IPNetwork: RouteTarget] = [:]
    private var foreign: [IPNetwork: RouteTarget]

    init(foreign: [IPNetwork: RouteTarget]) {
        self.foreign = foreign
    }

    func add(_ network: IPNetwork, _ target: RouteTarget, replace: Bool) -> AddOutcome {
        lock.withLock {
            if let existing = foreign[network], !replace { return .conflict(existing, replaceable: true) }
            entries[network] = target
            return .added(interface: Self.interface(of: target))
        }
    }

    func remove(_ network: IPNetwork) { lock.withLock { _ = entries.removeValue(forKey: network) } }
    func list() -> [HelperRoute] { lock.withLock { entries.map { HelperRoute(network: $0.key, target: $0.value) }.sorted { $0.network < $1.network } } }

    func interface(for address: IPAddress) -> String {
        lock.withLock {
            entries.first { $0.key.contains(address) }.map { Self.interface(of: $0.value) } ?? "en0"
        }
    }

    static func interface(of target: RouteTarget) -> String {
        switch target {
        case .interface(let name): name
        case .gateway: "en0"
        }
    }
}

final class DemoConnection: RouteHelperConnecting, @unchecked Sendable {
    let table: DemoTable
    init(table: DemoTable) { self.table = table }
    func add(_ network: IPNetwork, target: RouteTarget, replace: Bool) async throws(HelperConnectionError) -> AddOutcome {
        table.add(network, target, replace: replace)
    }
    func remove(_ network: IPNetwork) async throws(HelperConnectionError) -> Bool { table.remove(network); return true }
    func list() async throws(HelperConnectionError) -> [HelperRoute] { table.list() }
    func onClose(_ handler: @escaping @Sendable () -> Void) {}
}

struct DemoLauncher: RouteHelperLaunching {
    let table: DemoTable
    func launch(prompt: String) async throws(RouteLaunchError) -> any RouteHelperConnecting { DemoConnection(table: table) }
}

struct DemoNetwork: NetworkObserving {
    func snapshot() async -> NetworkSnapshot {
        NetworkSnapshot(interfaces: [RouteDemo.officeVPN, RouteDemo.homeVPN, RouteDemo.wifi], physical: RouteDemo.wifi)
    }
    func changes() -> AsyncStream<Void> { AsyncStream { _ in } }
}

struct DemoResolver: HostResolving {
    /// A name with an IPv6 address too, which the IPv4-only office VPN cannot carry.
    static let dualStackName = "edge.example.com"

    func resolve(_ name: String) async -> [IPAddress]? {
        if name == Self.dualStackName { return [IPAddress("192.168.50.110")!, IPAddress("2001:db8:50::110")!] }
        return name.hasSuffix(".example.net") || name.hasSuffix(".example.com") ? [IPAddress("192.168.50.100")!] : nil
    }
}

struct DemoLookup: RouteLookup {
    let table: DemoTable
    func bestMatch(_ address: IPAddress) -> RouteTableEntry? {
        RouteTableEntry(network: IPNetwork(host: address), flags: 0, gateway: nil, interfaceName: table.interface(for: address))
    }
    func exact(_ network: IPNetwork) -> RouteTableEntry? { nil }
}
#endif
