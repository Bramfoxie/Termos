import Foundation
import Observation
import TermosRoutes
import TermosStore

/// The draft behind the route editor: where traffic goes and which way it leaves the Mac.
/// A typed list of addresses saves one route for each.
@MainActor
@Observable
public final class RouteEditorModel: Identifiable {
    public enum Field: Hashable, Sendable {
        case name, destination, via, general
    }

    public enum Way: Hashable, Sendable {
        case direct
        case interface(InterfaceIdentity)
    }

    public let id = UUID()
    public let routeID: UUID
    public let isNew: Bool

    public var name = "" { didSet { clear(.name) } }
    public var enabled = true
    public var destinationKind: RouteDestinationKind = .address { didSet { clear(.destination) } }
    public var hostID: UUID? { didSet { clear(.destination) } }
    public var addressText = "" { didSet { clear(.destination) } }
    public var way: Way? { didSet { clear(.via) } }

    private var errorKeys: [Field: StoreError] = [:]
    /// A problem in the typed destination, shown under the field.
    public private(set) var destinationProblem: DestinationProblem?

    public enum DestinationProblem: Equatable, Sendable {
        case empty
        case chooseHost
        case entry(text: String, DestinationParser.Problem)
    }

    @ObservationIgnored private let environment: AppEnvironment

    public init(newTo host: UUID?, environment: AppEnvironment) {
        self.environment = environment
        routeID = UUID()
        isNew = true
        if let host {
            destinationKind = .host
            hostID = host
        }
        way = Self.defaultWay(environment.routing)
    }

    public init(editing route: NetworkRouteSnapshot, environment: AppEnvironment) {
        self.environment = environment
        routeID = route.id
        isNew = false
        name = route.name
        enabled = route.enabled
        destinationKind = route.destinationKind
        hostID = route.hostID
        addressText = route.address
        switch route.via {
        case .direct: way = .direct
        case .interface: way = route.interface.map { .interface(RouteRules.identity(from: $0)) }
        }
    }

    /// The first VPN, since sending a host through the VPN is the common case.
    private static func defaultWay(_ routing: RouteController) -> Way? {
        routing.interfaces.first { $0.kind == .vpn }.map { .interface($0.identity) }
    }

    public func error(_ field: Field) -> StoreError? { errorKeys[field] }

    private func clear(_ field: Field) {
        if errorKeys[field] != nil { errorKeys[field] = nil }
        if field == .destination, destinationProblem != nil { destinationProblem = nil }
    }

    /// The typed entries as the parser reads them.
    public var entries: [DestinationParser.Entry] { DestinationParser.parse(addressText) }

    /// The networks the draft sends somewhere, for the conflict check. Host names that need DNS
    /// are left out.
    public var networks: [IPNetwork] {
        switch destinationKind {
        case .address:
            return entries.compactMap { try? $0.result.get() }
        case .host:
            guard let host = environment.library.host(hostID),
                  let address = IPAddress(host.hostname.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")))
            else { return [] }
            return [IPNetwork(host: address)]
        }
    }

    public var via: RouteRule.Via? {
        switch way {
        case .direct: .direct
        case .interface(let identity): .interface(identity)
        case nil: nil
        }
    }

    /// Another enabled route that sends the same destination another way.
    public var conflictingRoute: NetworkRouteSnapshot? {
        guard let via else { return nil }
        let other = environment.routing.conflictingRule(networks: networks, via: via, excluding: isNew ? nil : routeID)
        return environment.library.route(other)
    }

    /// Checks the draft and returns the typed addresses to save, or nil for a host route.
    private func validate() -> [String]?? {
        var problems: [Field: StoreError] = [:]
        var addresses: [String]?
        if (try? StoreValidation.routeName(name)) == nil { problems[.name] = .invalidRouteName }
        switch destinationKind {
        case .host:
            if hostID == nil || environment.library.host(hostID) == nil {
                destinationProblem = .chooseHost
                problems[.destination] = .invalidRouteDestination
            }
        case .address:
            let entries = self.entries
            if entries.isEmpty {
                destinationProblem = .empty
                problems[.destination] = .invalidRouteDestination
            } else if let bad = entries.first(where: { if case .failure = $0.result { true } else { false } }),
                      case .failure(let problem) = bad.result {
                destinationProblem = .entry(text: bad.text, problem)
                problems[.destination] = .invalidRouteDestination
            } else {
                addresses = entries.compactMap { try? $0.result.get().cidr }
            }
        }
        if way == nil { problems[.via] = .invalidRouteInterface }
        errorKeys = problems
        guard problems.isEmpty else { return nil }
        return .some(addresses)
    }

    @discardableResult
    public func save() async -> Bool {
        guard let checked = validate(), let way else { return false }
        let viaKind: RouteVia
        let interface: RouteInterfaceIdentity?
        switch way {
        case .direct:
            viaKind = .direct
            interface = nil
        case .interface(let identity):
            viaKind = .interface
            interface = RouteRules.saved(identity)
        }
        let repository = environment.routes
        do {
            switch checked {
            case nil:
                let edit = NetworkRouteEdit(name: name, enabled: enabled, destinationKind: .host, hostID: hostID, via: viaKind, interface: interface)
                if isNew {
                    _ = try await repository.create([NewNetworkRoute(
                        id: routeID, name: name, enabled: enabled, destinationKind: .host, hostID: hostID, via: viaKind, interface: interface)])
                } else {
                    _ = try await repository.update(routeID, edit)
                }
            case .some(let addresses):
                if isNew {
                    let inputs = addresses.enumerated().map { index, address in
                        NewNetworkRoute(
                            id: index == 0 ? routeID : UUID(), name: name, enabled: enabled,
                            destinationKind: .address, address: address, via: viaKind, interface: interface)
                    }
                    if !inputs.isEmpty { _ = try await repository.create(inputs) }
                } else if let first = addresses.first {
                    let additional = addresses.dropFirst().map { address in
                        NewNetworkRoute(
                            name: name, enabled: enabled,
                            destinationKind: .address, address: address, via: viaKind, interface: interface)
                    }
                    _ = try await repository.update(routeID, NetworkRouteEdit(
                        name: name, enabled: enabled, destinationKind: .address, address: first, via: viaKind, interface: interface),
                        creating: additional)
                }
            }
            await environment.library.reload()
            return true
        } catch let error as StoreError {
            switch error {
            case .invalidRouteName: errorKeys = [.name: error]
            case .invalidRouteDestination, .unknownHost: errorKeys = [.destination: error]
            case .invalidRouteInterface: errorKeys = [.via: error]
            default: errorKeys = [.general: error]
            }
            await environment.library.reload()
            return false
        } catch {
            errorKeys = [.general: .saveFailed]
            return false
        }
    }
}
