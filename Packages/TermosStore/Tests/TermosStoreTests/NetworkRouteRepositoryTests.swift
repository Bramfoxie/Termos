import Foundation
import SwiftData
import Testing

@testable import TermosStore

private let vpn = RouteInterfaceIdentity(
    name: "utun4", kind: "vpn", serviceID: "service-1", vpnID: "vpn-1", displayName: "Office VPN", networks: ["10.8.0.2/24"])

@Test func routesAreCreatedInOrderWithTheirFields() async throws {
    let store = try StoreFixture()
    let host = try await store.hosts.create(NewHost(label: "nas", hostname: "nas.example.net"))
    let created = try await store.routes.create([
        NewNetworkRoute(name: " NAS ", destinationKind: .host, hostID: host.id, via: .interface, interface: vpn),
        NewNetworkRoute(destinationKind: .address, address: "203.0.113.0/24", via: .direct),
    ])
    #expect(created.map(\.sortIndex) == [0, 1])
    let routes = try await store.routes.list()
    #expect(routes.map(\.id) == created.map(\.id))
    #expect(routes[0].name == "NAS")
    #expect(routes[0].hostID == host.id)
    #expect(routes[0].hostLabel == "nas")
    #expect(routes[0].hostAddress == "nas.example.net")
    #expect(routes[0].address.isEmpty)
    #expect(routes[0].interface == vpn)
    #expect(routes[0].enabled)
    #expect(routes[1].destinationKind == .address)
    #expect(routes[1].address == "203.0.113.0/24")
    #expect(routes[1].via == .direct)
    #expect(routes[1].interface == nil)
}

@Test func creatingSeveralRoutesIsAllOrNothing() async throws {
    let store = try StoreFixture()
    await #expect(throws: StoreError.invalidRouteDestination) {
        try await store.routes.create([
            NewNetworkRoute(destinationKind: .address, address: "192.0.2.1", via: .direct),
            NewNetworkRoute(destinationKind: .address, address: "not an address", via: .direct),
        ])
    }
    #expect(try await store.routes.list().isEmpty)
}

@Test func routeFieldsAreValidated() async throws {
    let store = try StoreFixture()
    await #expect(throws: StoreError.unknownHost) {
        try await store.routes.create([NewNetworkRoute(destinationKind: .host, hostID: UUID(), via: .direct)])
    }
    await #expect(throws: StoreError.invalidRouteInterface) {
        try await store.routes.create([NewNetworkRoute(destinationKind: .address, address: "192.0.2.1", via: .interface)])
    }
    await #expect(throws: StoreError.invalidRouteInterface) {
        try await store.routes.create([NewNetworkRoute(
            destinationKind: .address, address: "192.0.2.1", via: .interface,
            interface: RouteInterfaceIdentity(name: "utun4; rm"))])
    }
    await #expect(throws: StoreError.invalidRouteName) {
        try await store.routes.create([NewNetworkRoute(
            name: "a\u{7}b", destinationKind: .address, address: "192.0.2.1", via: .direct)])
    }
    await #expect(throws: StoreError.invalidRouteDestination) {
        try await store.routes.create([NewNetworkRoute(destinationKind: .address, address: "", via: .direct)])
    }
}

@Test func updatingTheTargetClearsThePermissionToReplace() async throws {
    let store = try StoreFixture()
    let route = try #require(try await store.routes.create([
        NewNetworkRoute(destinationKind: .address, address: "192.0.2.10", via: .interface, interface: vpn),
    ]).first)
    #expect(try await store.routes.setReplacesExisting(true, for: route.id).replacesExisting)
    let renamed = try await store.routes.update(route.id, NetworkRouteEdit(
        name: "Printer", destinationKind: .address, address: "192.0.2.10", via: .interface, interface: vpn))
    #expect(renamed.replacesExisting)
    #expect(renamed.name == "Printer")
    let moved = try await store.routes.update(route.id, NetworkRouteEdit(
        name: "Printer", destinationKind: .address, address: "192.0.2.10", via: .direct))
    #expect(!moved.replacesExisting)
    #expect(moved.interface == nil)
}

@Test func updatingOneRouteAndCreatingMoreIsAllOrNothing() async throws {
    let store = try StoreFixture()
    let route = try #require(try await store.routes.create([
        NewNetworkRoute(name: "Printer", destinationKind: .address, address: "192.0.2.10", via: .direct),
    ]).first)
    _ = try await store.routes.setReplacesExisting(true, for: route.id)
    let before = try await store.routes.get(route.id)

    // The second additional route is invalid, so the edit and the first
    // additional route must not be stored either.
    await #expect(throws: StoreError.invalidRouteDestination) {
        try await store.routes.update(route.id, NetworkRouteEdit(
            name: "Renamed", destinationKind: .address, address: "192.0.2.11", via: .direct),
            creating: [
                NewNetworkRoute(name: "Renamed", destinationKind: .address, address: "192.0.2.12", via: .direct),
                NewNetworkRoute(name: "Renamed", destinationKind: .address, address: "not an address", via: .direct),
            ])
    }
    #expect(try await store.routes.list() == [before])

    await #expect(throws: StoreError.saveFailed) {
        try await store.routes.update(route.id, NetworkRouteEdit(
            name: "Renamed", destinationKind: .address, address: "192.0.2.11", via: .direct),
            creating: [
                NewNetworkRoute(id: route.id, name: "Renamed", destinationKind: .address, address: "192.0.2.12", via: .direct),
            ])
    }
    #expect(try await store.routes.list() == [before])

    let saved = try await store.routes.update(route.id, NetworkRouteEdit(
        name: "Renamed", destinationKind: .address, address: "192.0.2.11", via: .direct),
        creating: [
            NewNetworkRoute(name: "Renamed", destinationKind: .address, address: "192.0.2.12", via: .direct),
        ])
    #expect(saved.map(\.id) == [route.id] + saved.dropFirst().map(\.id))
    #expect(saved.count == 2)
    #expect(saved[0].name == "Renamed")
    #expect(saved[0].address == "192.0.2.11")
    #expect(!saved[0].replacesExisting)
    #expect(saved[1].address == "192.0.2.12")
    #expect(try await store.routes.list().map(\.id) == saved.map(\.id))
}

@Test func routesFollowEditsOfTheirHost() async throws {
    let store = try StoreFixture()
    let host = try await store.hosts.create(NewHost(label: "nas", hostname: "192.0.2.50"))
    let route = try #require(try await store.routes.create([
        NewNetworkRoute(destinationKind: .host, hostID: host.id, via: .direct),
    ]).first)
    _ = try await store.hosts.update(host.id, HostEdit(label: "nas", hostname: "192.0.2.51"))
    #expect(try await store.routes.get(route.id).hostAddress == "192.0.2.51")
}

@Test func deletingAHostDeletesItsRoutesOnly() async throws {
    let store = try StoreFixture()
    let nas = try await store.hosts.create(NewHost(label: "nas", hostname: "192.0.2.50"))
    let other = try await store.hosts.create(NewHost(label: "other", hostname: "192.0.2.60"))
    _ = try await store.routes.create([
        NewNetworkRoute(destinationKind: .host, hostID: nas.id, via: .direct),
        NewNetworkRoute(destinationKind: .host, hostID: other.id, via: .direct),
        NewNetworkRoute(destinationKind: .address, address: "198.51.100.7", via: .direct),
    ])
    try await store.hosts.delete(nas.id)
    let routes = try await store.routes.list()
    #expect(routes.count == 2)
    #expect(routes.map(\.hostID) == [other.id, nil])
}

@Test func routesReorderToggleAndDelete() async throws {
    let store = try StoreFixture()
    let created = try await store.routes.create([
        NewNetworkRoute(destinationKind: .address, address: "192.0.2.1", via: .direct),
        NewNetworkRoute(destinationKind: .address, address: "192.0.2.2", via: .direct),
    ])
    let reordered = try await store.routes.reorder(created.map(\.id).reversed())
    #expect(reordered.map(\.address) == ["192.0.2.2", "192.0.2.1"])
    #expect(!(try await store.routes.setEnabled(false, for: created[0].id).enabled))
    try await store.routes.delete(created[0].id)
    #expect(try await store.routes.list().map(\.address) == ["192.0.2.2"])
    await #expect(throws: StoreError.recordNotFound) { try await store.routes.get(created[0].id) }
}

@Test func aConfirmedInterfaceIsRememberedAsAFurtherIdentity() async throws {
    let store = try StoreFixture()
    let tun = RouteInterfaceIdentity(name: "utun4", kind: "vpn", networks: ["10.8.0.0/24"], addresses: ["10.8.0.2"])
    let route = try #require(try await store.routes.create([
        NewNetworkRoute(destinationKind: .address, address: "192.0.2.1", via: .interface, interface: tun),
    ]).first)
    let confirmed = RouteInterfaceIdentity(name: "utun6", kind: "vpn", networks: ["10.8.0.0/24"], addresses: ["10.8.0.5"])
    _ = try await store.routes.addInterfaceIdentity(confirmed, for: route.id)
    let updated = try await store.routes.addInterfaceIdentity(confirmed, for: route.id)
    #expect(updated.interface?.alternates == [confirmed])
    #expect(updated.interface?.addresses == ["10.8.0.2"])
    for index in 0..<10 {
        _ = try await store.routes.addInterfaceIdentity(
            RouteInterfaceIdentity(name: "utun\(10 + index)", kind: "vpn", addresses: ["10.8.0.\(10 + index)"]), for: route.id)
    }
    let listed = try #require(try await store.routes.get(route.id).interface)
    #expect(listed.alternates.count == StoreValidation.maxRouteInterfaceAlternates)
    #expect(listed.alternates.last?.name == "utun19")
}

@Test func savedInterfacesOfTheFirstFormatStillRead() throws {
    let version1 = Data(#"{"version":1,"identity":{"name":"utun4","kind":"vpn","networks":["10.8.0.0/24"]}}"#.utf8)
    let identity = try #require(NetworkRoute.decodeInterface(version1))
    #expect(identity.networks == ["10.8.0.0/24"])
    #expect(identity.addresses.isEmpty)
    #expect(identity.alternates.isEmpty)
}

@Test func interfaceAddressesAreValidated() async throws {
    let store = try StoreFixture()
    await #expect(throws: StoreError.invalidRouteInterface) {
        try await store.routes.create([NewNetworkRoute(
            destinationKind: .address, address: "192.0.2.1", via: .interface,
            interface: RouteInterfaceIdentity(name: "utun4", addresses: ["10.8.0.2/24"]))])
    }
    await #expect(throws: StoreError.invalidRouteInterface) {
        try await store.routes.create([NewNetworkRoute(
            destinationKind: .address, address: "192.0.2.1", via: .interface,
            interface: RouteInterfaceIdentity(name: "utun4", alternates: [
                RouteInterfaceIdentity(name: "utun5", alternates: [RouteInterfaceIdentity(name: "utun6")]),
            ]))])
    }
}
