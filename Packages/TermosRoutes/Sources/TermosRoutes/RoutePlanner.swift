import Foundation
import TermosRouteCore

/// One route the rules want in the table.
public struct DesiredRoute: Sendable, Equatable {
    public let network: IPNetwork
    public let target: RouteTarget
    /// The interface traffic to `network` should leave through.
    public let interfaceName: String
    public let replace: Bool
    public let ruleID: UUID

    public init(network: IPNetwork, target: RouteTarget, interfaceName: String, replace: Bool, ruleID: UUID) {
        self.network = network
        self.target = target
        self.interfaceName = interfaceName
        self.replace = replace
        self.ruleID = ruleID
    }
}

/// A route the helper holds, as it lists them.
public struct HelperRoute: Sendable, Equatable {
    public let network: IPNetwork
    public let target: RouteTarget
    public let displaced: RouteTarget?
    /// False when the table no longer has the route as the helper added it.
    public let isPresent: Bool

    public init(network: IPNetwork, target: RouteTarget, displaced: RouteTarget? = nil, isPresent: Bool = true) {
        self.network = network
        self.target = target
        self.displaced = displaced
        self.isPresent = isPresent
    }
}

public enum HostResolution: Sendable, Equatable {
    case pending
    case resolved([IPAddress])
    case failed
}

public enum RuleProblem: Sendable, Equatable {
    case badAddress(String)
    case forbidden(RoutePolicy.Violation)
    case unresolvable(String)
    /// The chosen interface carries none of the destination's address families.
    case familyNotCarried
}

/// What the rules want before anything is applied.
public enum PlannedState: Sendable, Equatable {
    case off
    case resolving
    /// The saved interface is missing or ambiguous now.
    case waitingForInterface(InterfaceMatcher.Match)
    /// No Wi-Fi or Ethernet network with a router is connected.
    case waitingForNetwork
    /// An earlier rule sends the same destination elsewhere.
    case duplicate(of: UUID)
    case invalid(RuleProblem)
    case routes([DesiredRoute])
}

/// An address of a rule that gets no route, and why.
public struct UnroutedPart: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// The chosen interface has no address of this family.
        case familyNotCarried
        /// The physical network has no router for this family.
        case noRouter
        /// A more specific route inside the rule's subnet sends this part elsewhere.
        case moreSpecificRoute
    }

    public let network: IPNetwork
    public let reason: Reason
    /// The interface that traffic to `network` leaves through instead, when known.
    public var interfaceName: String?

    public init(network: IPNetwork, reason: Reason, interfaceName: String? = nil) {
        self.network = network
        self.reason = reason
        self.interfaceName = interfaceName
    }
}

public struct RoutePlan: Sendable, Equatable {
    public var desired: [DesiredRoute]
    public var states: [UUID: PlannedState]
    /// Addresses of rules in `.routes` state that get no route.
    public var unrouted: [UUID: [UnroutedPart]] = [:]
}

public struct RouteChanges: Sendable, Equatable {
    public var remove: [IPNetwork]
    public var add: [DesiredRoute]
}

/// Desired state from rules and the network, and the changes that reach it. Pure functions.
public enum RoutePlanner {
    public static func plan(rules: [RouteRule], network: NetworkSnapshot, resolutions: [String: HostResolution]) -> RoutePlan {
        var desired: [DesiredRoute] = []
        var claims: [IPNetwork: (rule: UUID, target: RouteTarget)] = [:]
        var states: [UUID: PlannedState] = [:]
        var unrouted: [UUID: [UnroutedPart]] = [:]
        for rule in rules {
            guard rule.enabled else {
                states[rule.id] = .off
                continue
            }
            let routes: [DesiredRoute]
            var skipped: [UnroutedPart] = []
            switch destinations(of: rule, resolutions: resolutions) {
            case .resolving:
                states[rule.id] = .resolving
                continue
            case .problem(let problem):
                states[rule.id] = .invalid(problem)
                continue
            case .networks(let networks):
                switch targets(for: rule, networks: networks, network: network) {
                case .waiting(let state):
                    states[rule.id] = state
                    continue
                case .routes(let planned, let parts):
                    routes = planned
                    skipped = parts
                }
            }
            if let clash = routes.lazy.compactMap({ route in
                claims[route.network].flatMap { $0.target != route.target ? $0.rule : nil }
            }).first {
                states[rule.id] = .duplicate(of: clash)
                continue
            }
            for route in routes where claims[route.network] == nil {
                claims[route.network] = (rule.id, route.target)
                desired.append(route)
            }
            states[rule.id] = .routes(routes)
            if !skipped.isEmpty { unrouted[rule.id] = skipped }
        }
        return RoutePlan(desired: desired, states: states, unrouted: unrouted)
    }

    /// Host names that must be looked up before the rules can be planned.
    public static func hostNames(in rules: [RouteRule]) -> Set<String> {
        Set(rules.compactMap { rule -> String? in
            guard rule.enabled, case .host(_, _, let address) = rule.destination else { return nil }
            return literal(address) == nil ? address.lowercased() : nil
        })
    }

    /// Owned routes that must go and desired routes that must be added. A held route that is
    /// missing from the table is added again.
    public static func changes(desired: [DesiredRoute], owned: [HelperRoute]) -> RouteChanges {
        let wanted = Dictionary(desired.map { ($0.network, $0) }, uniquingKeysWith: { first, _ in first })
        let held = Dictionary(owned.map { ($0.network, $0) }, uniquingKeysWith: { first, _ in first })
        let remove = owned.filter { wanted[$0.network]?.target != $0.target }.map(\.network)
        let add = desired.filter { route in
            guard let current = held[route.network] else { return true }
            return current.target != route.target || !current.isPresent
        }
        return RouteChanges(remove: remove, add: add)
    }

    /// The first enabled rule other than `excluding` that sends one of `networks` another way.
    public static func conflictingRule(
        networks: [IPNetwork],
        via: RouteRule.Via,
        excluding id: UUID?,
        among rules: [RouteRule],
        resolutions: [String: HostResolution]
    ) -> UUID? {
        let wanted = Set(networks)
        for rule in rules where rule.enabled && rule.id != id && rule.via != via {
            if case .networks(let theirs) = destinations(of: rule, resolutions: resolutions), !wanted.isDisjoint(with: theirs) {
                return rule.id
            }
        }
        return nil
    }

    enum Destinations: Equatable {
        case resolving
        case problem(RuleProblem)
        case networks([IPNetwork])
    }

    static func destinations(of rule: RouteRule, resolutions: [String: HostResolution]) -> Destinations {
        switch rule.destination {
        case .invalid(let text):
            return .problem(.badAddress(text))
        case .network(let network):
            if let violation = RoutePolicy.violation(for: network) { return .problem(.forbidden(violation)) }
            return .networks([network])
        case .host(_, _, let address):
            let addresses: [IPAddress]
            if let literal = literal(address) {
                addresses = [literal]
            } else {
                switch resolutions[address.lowercased()] {
                case nil, .pending: return .resolving
                case .failed: return .problem(.unresolvable(address))
                case .resolved(let resolved): addresses = resolved
                }
            }
            let networks = Array(Set(addresses.map(IPNetwork.init(host:)))).sorted()
            let allowed = networks.filter { RoutePolicy.violation(for: $0) == nil }
            if allowed.isEmpty {
                if let first = networks.first, let violation = RoutePolicy.violation(for: first) {
                    return .problem(.forbidden(violation))
                }
                return .problem(.unresolvable(address))
            }
            return .networks(allowed)
        }
    }

    private enum Targets {
        case waiting(PlannedState)
        case routes([DesiredRoute], unrouted: [UnroutedPart])
    }

    private static func targets(for rule: RouteRule, networks: [IPNetwork], network: NetworkSnapshot) -> Targets {
        switch rule.via {
        case .interface(let identity):
            switch InterfaceMatcher.match(identity, in: network.interfaces) {
            case .found(let interface):
                let carried = networks.filter { interface.carries($0.family) }
                guard !carried.isEmpty else { return .waiting(.invalid(.familyNotCarried)) }
                let unrouted = networks.filter { !interface.carries($0.family) }
                    .map { UnroutedPart(network: $0, reason: .familyNotCarried) }
                return .routes(carried.map { destination in
                    let target: RouteTarget
                    if !interface.isPointToPoint, interface.kind != .vpn, let router = interface.router(for: destination.family) {
                        target = .gateway(router)
                    } else {
                        target = .interface(interface.name)
                    }
                    return DesiredRoute(network: destination, target: target, interfaceName: interface.name, replace: rule.replacesExisting, ruleID: rule.id)
                }, unrouted: unrouted)
            case let match:
                return .waiting(.waitingForInterface(match))
            }
        case .direct:
            guard let physical = network.physical else { return .waiting(.waitingForNetwork) }
            let routes = networks.compactMap { destination -> DesiredRoute? in
                guard let router = physical.router(for: destination.family) else { return nil }
                return DesiredRoute(network: destination, target: .gateway(router), interfaceName: physical.name, replace: rule.replacesExisting, ruleID: rule.id)
            }
            let unrouted = networks.filter { physical.router(for: $0.family) == nil }
                .map { UnroutedPart(network: $0, reason: .noRouter) }
            return routes.isEmpty ? .waiting(.waitingForNetwork) : .routes(routes, unrouted: unrouted)
        }
    }

    private static func literal(_ address: String) -> IPAddress? {
        let trimmed = address.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        return IPAddress(trimmed)
    }
}
