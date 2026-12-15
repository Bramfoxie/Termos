import Foundation
import TermosRouteCore

public enum InterfaceKind: String, Sendable, Codable, CaseIterable {
    case vpn
    case wifi
    case ethernet
    case other

    /// Names of these kinds stay the same between connections.
    public var hasStableName: Bool { self == .wifi || self == .ethernet }
}

/// A network interface as the system reports it now.
public struct NetworkInterface: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let kind: InterfaceKind
    public let isPointToPoint: Bool
    /// The interface's own addresses with their subnets, such as 10.8.0.2/24.
    public let addresses: [InterfaceAddress]
    public let serviceID: String?
    public let vpnID: String?
    /// The service or VPN name, such as `Wi-Fi` or the name of a VPN configuration.
    public let displayName: String?
    public let routerV4: GatewayAddress?
    public let routerV6: GatewayAddress?

    public init(
        name: String,
        kind: InterfaceKind,
        isPointToPoint: Bool = false,
        addresses: [InterfaceAddress] = [],
        serviceID: String? = nil,
        vpnID: String? = nil,
        displayName: String? = nil,
        routerV4: GatewayAddress? = nil,
        routerV6: GatewayAddress? = nil
    ) {
        self.name = name
        self.kind = kind
        self.isPointToPoint = isPointToPoint
        self.addresses = addresses
        self.serviceID = serviceID
        self.vpnID = vpnID
        self.displayName = displayName
        self.routerV4 = routerV4
        self.routerV6 = routerV6
    }

    /// The subnets of the interface's own addresses.
    public var networks: [IPNetwork] { addresses.map(\.network) }

    public func carries(_ family: IPAddress.Family) -> Bool {
        addresses.contains { $0.address.family == family }
    }

    public func router(for family: IPAddress.Family) -> GatewayAddress? {
        family == .v4 ? routerV4 : routerV6
    }

    /// What the user's choice of this interface is saved as.
    public var identity: InterfaceIdentity {
        InterfaceIdentity(
            name: name, kind: kind, serviceID: serviceID, vpnID: vpnID, displayName: displayName, networks: networks,
            addresses: addresses.map(\.address))
    }
}

public struct InterfaceAddress: Sendable, Equatable, Hashable {
    public let address: IPAddress
    public let prefix: Int

    public init(address: IPAddress, prefix: Int) {
        self.address = address
        self.prefix = min(max(prefix, 0), address.family.bitCount)
    }

    public var network: IPNetwork { IPNetwork(address: address.masked(to: prefix), prefix: prefix)! }
}

/// The interfaces present now and the physical network that "directly" means.
public struct NetworkSnapshot: Sendable, Equatable {
    public let interfaces: [NetworkInterface]
    /// The Wi-Fi or Ethernet interface with a router that comes first in the service order.
    public let physical: NetworkInterface?

    public init(interfaces: [NetworkInterface], physical: NetworkInterface?) {
        self.interfaces = interfaces
        self.physical = physical
    }

    public static let empty = NetworkSnapshot(interfaces: [], physical: nil)
}

/// What identified an interface when the user chose it.
public struct InterfaceIdentity: Sendable, Equatable, Hashable {
    public var name: String
    public var kind: InterfaceKind
    public var serviceID: String?
    public var vpnID: String?
    public var displayName: String?
    public var networks: [IPNetwork]
    /// The interface's own addresses when it was chosen.
    public var addresses: [IPAddress]
    /// Interfaces the user confirmed as this one later.
    public var alternates: [InterfaceIdentity]

    public init(
        name: String,
        kind: InterfaceKind,
        serviceID: String? = nil,
        vpnID: String? = nil,
        displayName: String? = nil,
        networks: [IPNetwork] = [],
        addresses: [IPAddress] = [],
        alternates: [InterfaceIdentity] = []
    ) {
        self.name = name
        self.kind = kind
        self.serviceID = serviceID
        self.vpnID = vpnID
        self.displayName = displayName
        self.networks = networks
        self.addresses = addresses
        self.alternates = alternates
    }
}

/// A rule as the route engine sees it.
public struct RouteRule: Sendable, Equatable, Identifiable {
    public enum Destination: Sendable, Equatable {
        /// A saved host; `address` is its host name or address now.
        case host(id: UUID, label: String, address: String)
        case network(IPNetwork)
        /// A typed destination that is not a valid network, kept so the rule can show why.
        case invalid(String)
    }

    public enum Via: Sendable, Equatable, Hashable {
        case interface(InterfaceIdentity)
        case direct
    }

    public let id: UUID
    public let name: String
    public let enabled: Bool
    public let destination: Destination
    public let via: Via
    public let replacesExisting: Bool

    public init(id: UUID, name: String = "", enabled: Bool = true, destination: Destination, via: Via, replacesExisting: Bool = false) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.destination = destination
        self.via = via
        self.replacesExisting = replacesExisting
    }
}
