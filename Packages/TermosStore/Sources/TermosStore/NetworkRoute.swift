import Foundation
import SwiftData

/// Where the traffic of a route goes to.
public enum RouteDestinationKind: Int, Codable, Sendable, CaseIterable {
    /// The addresses of a saved host, looked up again when the host's address changes.
    case host = 0
    /// An IPv4 or IPv6 address or subnet typed by the user.
    case address = 1
}

/// Which way the traffic of a route leaves this Mac.
public enum RouteVia: Int, Codable, Sendable, CaseIterable {
    /// One network interface, found again by `RouteInterfaceIdentity` after it reconnects.
    case interface = 0
    /// The router of the primary Wi-Fi or Ethernet network, past any VPN.
    case direct = 1
}

/// What identified an interface when the user chose it. Interface names of VPNs change
/// between connections, so the other fields find the interface again.
public struct RouteInterfaceIdentity: Codable, Sendable, Equatable, Hashable {
    public var name: String
    /// `vpn`, `wifi`, `ethernet` or `other`.
    public var kind: String
    /// The System Configuration service the interface belonged to.
    public var serviceID: String?
    /// The VPN configuration the interface belonged to.
    public var vpnID: String?
    /// The service or VPN name shown to the user.
    public var displayName: String?
    /// The interface's own subnets in CIDR notation, such as `10.8.0.0/24`.
    public var networks: [String]
    /// The interface's own addresses, such as `10.8.0.2`.
    public var addresses: [String]
    /// Interfaces the user confirmed as this one later, newest last. They have no alternates of
    /// their own.
    public var alternates: [RouteInterfaceIdentity]

    public init(
        name: String,
        kind: String = "other",
        serviceID: String? = nil,
        vpnID: String? = nil,
        displayName: String? = nil,
        networks: [String] = [],
        addresses: [String] = [],
        alternates: [RouteInterfaceIdentity] = []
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

    private enum CodingKeys: String, CodingKey {
        case name, kind, serviceID, vpnID, displayName, networks, addresses, alternates
    }

    /// Payloads of version 1 have no addresses and no alternates.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        kind = try container.decode(String.self, forKey: .kind)
        serviceID = try container.decodeIfPresent(String.self, forKey: .serviceID)
        vpnID = try container.decodeIfPresent(String.self, forKey: .vpnID)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        networks = try container.decodeIfPresent([String].self, forKey: .networks) ?? []
        addresses = try container.decodeIfPresent([String].self, forKey: .addresses) ?? []
        alternates = try container.decodeIfPresent([RouteInterfaceIdentity].self, forKey: .alternates) ?? []
    }
}

struct RouteInterfacePayload: Codable, Sendable {
    var version: Int
    var identity: RouteInterfaceIdentity
}

@Model
public final class NetworkRoute {
    @Attribute(.unique) public var id: UUID = UUID()
    public var name: String = ""
    public var enabled: Bool = true
    public var destinationKindRaw: Int = RouteDestinationKind.address.rawValue
    public var host: Host? = nil
    public var address: String = ""
    public var viaRaw: Int = RouteVia.interface.rawValue
    public var interfaceData: Data = Data()
    /// The user allowed this route to replace a static route that Termos did not add.
    public var replacesExisting: Bool = false
    public var sortIndex: Int = 0
    public var createdAt: Date = Date()

    public init(
        id: UUID = UUID(),
        name: String = "",
        enabled: Bool = true,
        destinationKind: RouteDestinationKind = .address,
        host: Host? = nil,
        address: String = "",
        via: RouteVia = .interface,
        replacesExisting: Bool = false,
        sortIndex: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.destinationKindRaw = destinationKind.rawValue
        self.host = host
        self.address = address
        self.viaRaw = via.rawValue
        self.replacesExisting = replacesExisting
        self.sortIndex = sortIndex
        self.createdAt = createdAt
    }

    public var destinationKind: RouteDestinationKind {
        get { RouteDestinationKind(rawValue: destinationKindRaw) ?? .address }
        set { destinationKindRaw = newValue.rawValue }
    }

    public var via: RouteVia {
        get { RouteVia(rawValue: viaRaw) ?? .interface }
        set { viaRaw = newValue.rawValue }
    }

    public static let interfaceVersion = 2

    public static func encodeInterface(_ identity: RouteInterfaceIdentity?) -> Data? {
        guard let identity else { return Data() }
        return try? JSONEncoder().encode(RouteInterfacePayload(version: interfaceVersion, identity: identity))
    }

    /// Nil for empty or unreadable data.
    public static func decodeInterface(_ data: Data) -> RouteInterfaceIdentity? {
        guard !data.isEmpty,
              let payload = try? JSONDecoder().decode(RouteInterfacePayload.self, from: data),
              (1...interfaceVersion).contains(payload.version) else {
            return nil
        }
        return payload.identity
    }
}

public struct NetworkRouteSnapshot: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let enabled: Bool
    public let destinationKind: RouteDestinationKind
    public let hostID: UUID?
    public let hostLabel: String?
    /// The saved host's address at the time of the snapshot.
    public let hostAddress: String?
    public let address: String
    public let via: RouteVia
    public let interface: RouteInterfaceIdentity?
    public let replacesExisting: Bool
    public let sortIndex: Int
    public let createdAt: Date

    public init(
        id: UUID,
        name: String,
        enabled: Bool,
        destinationKind: RouteDestinationKind,
        hostID: UUID?,
        hostLabel: String?,
        hostAddress: String?,
        address: String,
        via: RouteVia,
        interface: RouteInterfaceIdentity?,
        replacesExisting: Bool,
        sortIndex: Int,
        createdAt: Date
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.destinationKind = destinationKind
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.hostAddress = hostAddress
        self.address = address
        self.via = via
        self.interface = interface
        self.replacesExisting = replacesExisting
        self.sortIndex = sortIndex
        self.createdAt = createdAt
    }

    public init(_ route: NetworkRoute) {
        self.init(
            id: route.id,
            name: route.name,
            enabled: route.enabled,
            destinationKind: route.destinationKind,
            hostID: route.host?.id,
            hostLabel: route.host?.label,
            hostAddress: route.host?.hostname,
            address: route.address,
            via: route.via,
            interface: NetworkRoute.decodeInterface(route.interfaceData),
            replacesExisting: route.replacesExisting,
            sortIndex: route.sortIndex,
            createdAt: route.createdAt
        )
    }
}
