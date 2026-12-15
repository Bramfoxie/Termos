import Foundation
import TermosRoutes
import TermosStore

/// Converts between saved routes and the rules the route engine works with.
enum RouteRules {
    static func rules(from routes: [NetworkRouteSnapshot]) -> [RouteRule] {
        routes.map(rule(from:))
    }

    static func rule(from route: NetworkRouteSnapshot) -> RouteRule {
        let destination: RouteRule.Destination
        switch route.destinationKind {
        case .host:
            if let id = route.hostID, let address = route.hostAddress {
                destination = .host(id: id, label: route.hostLabel ?? "", address: address)
            } else {
                destination = .invalid(route.hostLabel ?? "")
            }
        case .address:
            switch DestinationParser.parseOne(route.address) {
            case .success(let network): destination = .network(network)
            case .failure: destination = .invalid(route.address)
            }
        }
        return RouteRule(
            id: route.id, name: route.name, enabled: route.enabled, destination: destination,
            via: via(route.via, route.interface), replacesExisting: route.replacesExisting)
    }

    static func via(_ via: RouteVia, _ saved: RouteInterfaceIdentity?) -> RouteRule.Via {
        switch via {
        case .direct: return .direct
        case .interface:
            // A missing identity matches no interface, so the rule waits instead of guessing.
            return .interface(saved.map(identity(from:)) ?? InterfaceIdentity(name: "", kind: .other))
        }
    }

    static func identity(from saved: RouteInterfaceIdentity) -> InterfaceIdentity {
        InterfaceIdentity(
            name: saved.name,
            kind: InterfaceKind(rawValue: saved.kind) ?? .other,
            serviceID: saved.serviceID,
            vpnID: saved.vpnID,
            displayName: saved.displayName,
            networks: saved.networks.compactMap { IPNetwork($0) },
            addresses: saved.addresses.compactMap { IPAddress($0) },
            alternates: saved.alternates.map(identity(from:)))
    }

    static func saved(_ identity: InterfaceIdentity) -> RouteInterfaceIdentity {
        RouteInterfaceIdentity(
            name: identity.name,
            kind: identity.kind.rawValue,
            serviceID: identity.serviceID,
            vpnID: identity.vpnID,
            displayName: identity.displayName,
            networks: identity.networks.map(\.cidr),
            addresses: identity.addresses.map(\.description),
            alternates: identity.alternates.map(saved))
    }
}
