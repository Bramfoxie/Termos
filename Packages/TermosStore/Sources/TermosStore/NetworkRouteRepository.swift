import Foundation
import SwiftData

public struct NewNetworkRoute: Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var destinationKind: RouteDestinationKind
    public var hostID: UUID?
    public var address: String
    public var via: RouteVia
    public var interface: RouteInterfaceIdentity?

    public init(
        id: UUID = UUID(),
        name: String = "",
        enabled: Bool = true,
        destinationKind: RouteDestinationKind,
        hostID: UUID? = nil,
        address: String = "",
        via: RouteVia,
        interface: RouteInterfaceIdentity? = nil
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.destinationKind = destinationKind
        self.hostID = hostID
        self.address = address
        self.via = via
        self.interface = interface
    }
}

public struct NetworkRouteEdit: Sendable {
    public var name: String
    public var enabled: Bool
    public var destinationKind: RouteDestinationKind
    public var hostID: UUID?
    public var address: String
    public var via: RouteVia
    public var interface: RouteInterfaceIdentity?

    public init(
        name: String = "",
        enabled: Bool = true,
        destinationKind: RouteDestinationKind,
        hostID: UUID? = nil,
        address: String = "",
        via: RouteVia,
        interface: RouteInterfaceIdentity? = nil
    ) {
        self.name = name
        self.enabled = enabled
        self.destinationKind = destinationKind
        self.hostID = hostID
        self.address = address
        self.via = via
        self.interface = interface
    }
}

public protocol NetworkRouteRepository: Sendable {
    @StoreActor func list() throws -> [NetworkRouteSnapshot]
    @StoreActor func get(_ id: UUID) throws -> NetworkRouteSnapshot
    /// Creates every route or none.
    @StoreActor func create(_ inputs: [NewNetworkRoute]) throws -> [NetworkRouteSnapshot]
    /// Changing the destination or the way out clears the permission to replace a foreign route.
    @StoreActor func update(_ id: UUID, _ edit: NetworkRouteEdit) throws -> NetworkRouteSnapshot
    /// Updates one route and creates the additional routes in the same save, or none.
    @StoreActor func update(_ id: UUID, _ edit: NetworkRouteEdit, creating additional: [NewNetworkRoute]) throws -> [NetworkRouteSnapshot]
    @StoreActor func delete(_ id: UUID) throws
    @StoreActor func reorder(_ ids: [UUID]) throws -> [NetworkRouteSnapshot]
    @StoreActor func setEnabled(_ enabled: Bool, for id: UUID) throws -> NetworkRouteSnapshot
    @StoreActor func setReplacesExisting(_ replaces: Bool, for id: UUID) throws -> NetworkRouteSnapshot
    /// Remembers `identity` as a further identity of the interface of a route, after the user
    /// confirmed that the interface is the saved one. The oldest alternates go beyond the limit.
    @StoreActor func addInterfaceIdentity(_ identity: RouteInterfaceIdentity, for id: UUID) throws -> NetworkRouteSnapshot
}

public struct LiveNetworkRouteRepository: NetworkRouteRepository {
    private let container: ModelContainer

    public init(container: ModelContainer) {
        self.container = container
    }

    public func list() throws -> [NetworkRouteSnapshot] {
        let context = ModelContext(container)
        return try context.fetch(FetchDescriptor<NetworkRoute>())
            .sorted { ($0.sortIndex, $0.createdAt, $0.id.uuidString) < ($1.sortIndex, $1.createdAt, $1.id.uuidString) }
            .map(NetworkRouteSnapshot.init)
    }

    public func get(_ id: UUID) throws -> NetworkRouteSnapshot {
        NetworkRouteSnapshot(try route(in: ModelContext(container), id: id))
    }

    public func create(_ inputs: [NewNetworkRoute]) throws -> [NetworkRouteSnapshot] {
        let context = ModelContext(container)
        let existing = try context.fetch(FetchDescriptor<NetworkRoute>())
        var ids = Set(existing.map(\.id))
        var sortIndex = StoreSupport.nextSortIndex(existing.map(\.sortIndex))
        var created: [NetworkRoute] = []
        for input in inputs {
            guard ids.insert(input.id).inserted else { throw StoreError.saveFailed }
            let fields = try Fields(
                name: input.name, destinationKind: input.destinationKind, hostID: input.hostID,
                address: input.address, via: input.via, interface: input.interface, context: context)
            let route = NetworkRoute(id: input.id, enabled: input.enabled, sortIndex: sortIndex)
            fields.apply(to: route)
            context.insert(route)
            created.append(route)
            sortIndex += 1
        }
        try StoreSupport.save(context)
        return created.map(NetworkRouteSnapshot.init)
    }

    public func update(_ id: UUID, _ edit: NetworkRouteEdit) throws -> NetworkRouteSnapshot {
        let context = ModelContext(container)
        let route = try route(in: context, id: id)
        let fields = try Fields(
            name: edit.name, destinationKind: edit.destinationKind, hostID: edit.hostID,
            address: edit.address, via: edit.via, interface: edit.interface, context: context)
        apply(fields, enabled: edit.enabled, to: route)
        try StoreSupport.save(context)
        return NetworkRouteSnapshot(route)
    }

    public func update(_ id: UUID, _ edit: NetworkRouteEdit, creating additional: [NewNetworkRoute]) throws -> [NetworkRouteSnapshot] {
        let context = ModelContext(container)
        let existing = try context.fetch(FetchDescriptor<NetworkRoute>())
        guard let route = existing.first(where: { $0.id == id }) else {
            throw StoreError.recordNotFound
        }
        var ids = Set(existing.map(\.id))
        let editFields = try Fields(
            name: edit.name, destinationKind: edit.destinationKind, hostID: edit.hostID,
            address: edit.address, via: edit.via, interface: edit.interface, context: context)
        var additions: [(input: NewNetworkRoute, fields: Fields)] = []
        for input in additional {
            guard ids.insert(input.id).inserted else { throw StoreError.saveFailed }
            let fields = try Fields(
                name: input.name, destinationKind: input.destinationKind, hostID: input.hostID,
                address: input.address, via: input.via, interface: input.interface, context: context)
            additions.append((input, fields))
        }
        apply(editFields, enabled: edit.enabled, to: route)
        var sortIndex = StoreSupport.nextSortIndex(existing.map(\.sortIndex))
        var created: [NetworkRoute] = [route]
        for addition in additions {
            let createdRoute = NetworkRoute(id: addition.input.id, enabled: addition.input.enabled, sortIndex: sortIndex)
            addition.fields.apply(to: createdRoute)
            context.insert(createdRoute)
            created.append(createdRoute)
            sortIndex += 1
        }
        try StoreSupport.save(context)
        return created.map(NetworkRouteSnapshot.init)
    }

    private func apply(_ fields: Fields, enabled: Bool, to route: NetworkRoute) {
        let before = NetworkRouteSnapshot(route)
        fields.apply(to: route)
        route.enabled = enabled
        let after = NetworkRouteSnapshot(route)
        if before.destinationKind != after.destinationKind || before.hostID != after.hostID
            || before.address != after.address || before.via != after.via || before.interface != after.interface {
            route.replacesExisting = false
        }
    }

    public func delete(_ id: UUID) throws {
        let context = ModelContext(container)
        context.delete(try route(in: context, id: id))
        try StoreSupport.save(context)
    }

    public func reorder(_ ids: [UUID]) throws -> [NetworkRouteSnapshot] {
        let context = ModelContext(container)
        let routes = try context.fetch(FetchDescriptor<NetworkRoute>())
        try StoreSupport.reorder(routes, ids: ids, idOf: \.id, setIndex: { $0.sortIndex = $1 })
        try StoreSupport.save(context)
        return try list()
    }

    public func setEnabled(_ enabled: Bool, for id: UUID) throws -> NetworkRouteSnapshot {
        let context = ModelContext(container)
        let route = try route(in: context, id: id)
        if enabled, route.via == .interface, NetworkRoute.decodeInterface(route.interfaceData) == nil {
            throw StoreError.invalidRouteInterface
        }
        route.enabled = enabled
        try StoreSupport.save(context)
        return NetworkRouteSnapshot(route)
    }

    public func setReplacesExisting(_ replaces: Bool, for id: UUID) throws -> NetworkRouteSnapshot {
        let context = ModelContext(container)
        let route = try route(in: context, id: id)
        route.replacesExisting = replaces
        try StoreSupport.save(context)
        return NetworkRouteSnapshot(route)
    }

    public func addInterfaceIdentity(_ identity: RouteInterfaceIdentity, for id: UUID) throws -> NetworkRouteSnapshot {
        let context = ModelContext(container)
        let route = try route(in: context, id: id)
        guard route.via == .interface, var saved = NetworkRoute.decodeInterface(route.interfaceData) else {
            throw StoreError.invalidRouteInterface
        }
        var alternate = identity
        alternate.alternates = []
        saved.alternates.removeAll { $0 == alternate }
        saved.alternates.append(alternate)
        saved.alternates = Array(saved.alternates.suffix(StoreValidation.maxRouteInterfaceAlternates))
        guard let data = NetworkRoute.encodeInterface(try StoreValidation.routeInterface(saved)) else {
            throw StoreError.invalidRouteInterface
        }
        route.interfaceData = data
        try StoreSupport.save(context)
        return NetworkRouteSnapshot(route)
    }

    @StoreActor
    private func route(in context: ModelContext, id: UUID) throws -> NetworkRoute {
        guard let route = try context.fetch(FetchDescriptor<NetworkRoute>()).first(where: { $0.id == id }) else {
            throw StoreError.recordNotFound
        }
        return route
    }

    /// Validated fields shared by create and update.
    private struct Fields {
        let name: String
        let destinationKind: RouteDestinationKind
        let host: Host?
        let address: String
        let via: RouteVia
        let interfaceData: Data

        @StoreActor
        init(
            name: String,
            destinationKind: RouteDestinationKind,
            hostID: UUID?,
            address: String,
            via: RouteVia,
            interface: RouteInterfaceIdentity?,
            context: ModelContext
        ) throws {
            self.name = try StoreValidation.routeName(name)
            self.destinationKind = destinationKind
            switch destinationKind {
            case .host:
                guard let hostID,
                      let host = try context.fetch(FetchDescriptor<Host>()).first(where: { $0.id == hostID }) else {
                    throw StoreError.unknownHost
                }
                self.host = host
                self.address = ""
            case .address:
                self.host = nil
                self.address = try StoreValidation.routeAddress(address)
            }
            self.via = via
            switch via {
            case .interface:
                guard let interface else { throw StoreError.invalidRouteInterface }
                guard let data = NetworkRoute.encodeInterface(try StoreValidation.routeInterface(interface)) else {
                    throw StoreError.saveFailed
                }
                interfaceData = data
            case .direct:
                interfaceData = Data()
            }
        }

        func apply(to route: NetworkRoute) {
            route.name = name
            route.destinationKind = destinationKind
            route.host = host
            route.address = address
            route.via = via
            route.interfaceData = interfaceData
        }
    }
}
