import Foundation
import TermosRoutes
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Routes", .removesDefaultsSuites)
struct RouteAppTests {
    private let office = InterfaceIdentity(name: "utun4", kind: .vpn, serviceID: "DEMO-SERVICE-OFFICE", vpnID: "DEMO-VPN-OFFICE", displayName: "Office VPN")

    private func demoEnvironment() throws -> AppEnvironment {
        AppEnvironment(
            container: try makeStoreContainer(inMemory: true),
            secretStore: InMemorySecretStore(),
            tokenStore: InMemorySecretStore(),
            secretStatus: .temporary(.isolatedRun),
            recordStatus: .temporary,
            defaults: makeDefaults(),
            routing: RouteDemo.controller())
    }

    @Test func aTypedListSavesOneRouteEach() async throws {
        let environment = try await makeEnvironment()
        let editor = RouteEditorModel(newTo: nil, environment: environment)
        editor.addressText = "192.0.2.10, 198.51.100.0/24\n2001:db8::1"
        editor.way = .interface(office)
        #expect(await editor.save())
        let routes = environment.library.routes
        #expect(routes.map(\.address) == ["192.0.2.10/32", "198.51.100.0/24", "2001:db8::1/128"])
        #expect(routes.allSatisfy { $0.via == .interface && $0.interface?.vpnID == "DEMO-VPN-OFFICE" })
        #expect(routes.first?.id == editor.routeID)
    }

    @Test func editingWithAListUpdatesTheRouteAndAddsTheRest() async throws {
        let environment = try await makeEnvironment()
        let first = RouteEditorModel(newTo: nil, environment: environment)
        first.addressText = "192.0.2.10"
        first.way = .direct
        #expect(await first.save())
        let saved = try #require(environment.library.routes.first)
        let editor = RouteEditorModel(editing: saved, environment: environment)
        editor.addressText = "192.0.2.11 192.0.2.12"
        #expect(await editor.save())
        let routes = environment.library.routes
        #expect(routes.count == 2)
        #expect(routes.first { $0.id == saved.id }?.address == "192.0.2.11/32")
        #expect(routes.contains { $0.address == "192.0.2.12/32" })
    }

    @Test func badDestinationsAreNamed() async throws {
        let environment = try await makeEnvironment()
        let editor = RouteEditorModel(newTo: nil, environment: environment)
        editor.way = .direct
        #expect(await editor.save() == false)
        #expect(editor.destinationProblem == .empty)
        editor.addressText = "192.0.2.10, 192.0.2.7/24"
        #expect(await editor.save() == false)
        #expect(editor.destinationProblem == .entry(text: "192.0.2.7/24", .hostBitsSet(suggestion: IPNetwork("192.0.2.0/24")!)))
        editor.addressText = "127.0.0.1"
        #expect(await editor.save() == false)
        #expect(editor.destinationProblem == .entry(text: "127.0.0.1", .forbidden(.loopback)))
        let message = RoutePresentation.problem(try #require(editor.destinationProblem), Localizer(language: .english))
        #expect(message.contains("127.0.0.1"))
        #expect(environment.library.routes.isEmpty)
    }

    @Test func aWayOutIsRequired() async throws {
        let environment = try await makeEnvironment()
        let editor = RouteEditorModel(newTo: nil, environment: environment)
        editor.addressText = "192.0.2.10"
        editor.way = nil
        #expect(await editor.save() == false)
        #expect(editor.error(.via) == .invalidRouteInterface)
    }

    @Test func aHostRouteFollowsTheHostAndGoesWithIt() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "nas", hostname: "192.0.2.40")
        let window = WindowModel(environment: environment)
        window.newRoute(toHost: host.id)
        let editor = try #require(window.routeEditor)
        #expect(window.selection == .routes)
        #expect(editor.destinationKind == .host)
        editor.way = .interface(office)
        #expect(await editor.save())
        let rule = RouteRules.rules(from: environment.library.routes)
        #expect(rule.first?.destination == .host(id: host.id, label: "nas", address: "192.0.2.40"))

        var edit = HostEdit(host)
        edit.hostname = "192.0.2.41"
        _ = try await environment.hosts.update(host.id, edit)
        await environment.library.reload()
        #expect(RouteRules.rules(from: environment.library.routes).first?.destination == .host(id: host.id, label: "nas", address: "192.0.2.41"))

        window.pendingDeletion = .host(try #require(environment.library.host(host.id)))
        await window.confirmDeletion()?.value
        #expect(environment.library.routes.isEmpty)
    }

    @Test func aConfirmedDeletionOutlivesTheDismissedAlert() async throws {
        let environment = try await makeEnvironment()
        let window = WindowModel(environment: environment)
        let route = try #require(try await environment.routes.create([
            NewNetworkRoute(destinationKind: .address, address: "192.0.2.40", via: .direct),
        ]).first)
        await environment.library.reload()

        window.pendingDeletion = .route(route)
        let deletion = window.confirmDeletion()
        window.pendingDeletion = nil
        await deletion?.value
        #expect(environment.library.routes.isEmpty)
    }

    @Test func theDeleteDialogMentionsRoutes() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "nas", hostname: "192.0.2.40")
        _ = try await environment.routes.create([
            NewNetworkRoute(destinationKind: .host, hostID: host.id, via: .direct),
            NewNetworkRoute(destinationKind: .host, hostID: host.id, via: .direct),
        ])
        await environment.library.reload()
        #expect(environment.library.routes(through: host.id).count == 2)
        let l = Localizer(language: .english)
        #expect(l(.deleteHostRoutes, 2) == "Its 2 routes are deleted too.")
        #expect(Localizer(language: .russian)(.deleteHostRoutes, 2) == "Его 2 маршрута тоже будут удалены.")
    }

    @Test func savedInterfacesRoundTrip() {
        let identity = InterfaceIdentity(name: "utun4", kind: .vpn, serviceID: "S", vpnID: "V", displayName: "Office VPN", networks: [IPNetwork("10.8.0.0/24")!])
        #expect(RouteRules.identity(from: RouteRules.saved(identity)) == identity)
        #expect(RouteRules.via(.interface, nil) == .interface(InterfaceIdentity(name: "", kind: .other)))
        #expect(RouteRules.via(.direct, RouteRules.saved(identity)) == .direct)
    }

    @Test func anInvalidSavedAddressStaysVisibleAsInvalid() {
        let route = NetworkRouteSnapshot(
            id: UUID(), name: "", enabled: true, destinationKind: .address, hostID: nil, hostLabel: nil, hostAddress: nil,
            address: "192.0.2.7/24", via: .direct, interface: nil, replacesExisting: false, sortIndex: 0, createdAt: .now)
        #expect(RouteRules.rule(from: route).destination == .invalid("192.0.2.7/24"))
    }

    @Test func theTestEnvironmentNeverStartsAHelper() async throws {
        let environment = try await makeEnvironment()
        await environment.routing.turnOn(prompt: "")
        #expect(environment.routing.access == .unavailable(.helperUnavailable))
    }

    @Test func demoRoutesApplyAndShowTheirState() async throws {
        let environment = try demoEnvironment()
        let host = try await addHost(environment, label: "nas", hostname: "192.168.50.40")
        let saved = RouteRules.saved(RouteDemo.officeVPN.identity)
        let routes = try await environment.routes.create([
            NewNetworkRoute(destinationKind: .host, hostID: host.id, via: .interface, interface: saved),
            NewNetworkRoute(destinationKind: .address, address: "172.20.0.0/16", via: .interface, interface: saved),
            NewNetworkRoute(destinationKind: .address, address: "198.51.100.7/32", via: .direct),
        ])
        await environment.library.reload()
        environment.routing.start()
        await environment.routing.turnOn(prompt: "")
        let routing = environment.routing
        #expect(await eventually {
            if case .applied = routing.statuses[routes[0].id] { true } else { false }
        })
        #expect(routing.statuses[routes[1].id] == .conflict(.interface("en0"), replaceable: true))
        #expect(await eventually {
            if case .applied(let applied) = routing.statuses[routes[2].id] { applied.first?.gateway != nil } else { false }
        })
        let l = Localizer(language: .english)
        let conflict = RoutePresentation.status(routing.statuses[routes[1].id], route: routes[1], library: environment.library, l)
        #expect(conflict.canReplace)

        await environment.library.reload()
        await WindowModel(environment: environment).actions.replaceExistingRoute(routes[1].id)
        #expect(await eventually {
            if case .applied = routing.statuses[routes[1].id] { true } else { false }
        })

        await routing.turnOff()
        #expect(routing.statuses[routes[0].id] == .inactive)
        routing.stop()
    }

    @Test func aRouteThatIsNotStaticIsNotOfferedForReplacing() async throws {
        let environment = try demoEnvironment()
        let routes = try await environment.routes.create([
            NewNetworkRoute(destinationKind: .address, address: "172.20.0.0/16", via: .direct),
        ])
        let l = Localizer(language: .english)
        let locked = RoutePresentation.status(
            .conflict(.interface("en0"), replaceable: false), route: routes[0], library: environment.library, l)
        #expect(!locked.canReplace)
        #expect(locked.detail == l(.routeConflictLockedDetail, "en0"))
        let open = RoutePresentation.status(
            .conflict(.interface("en0"), replaceable: true), route: routes[0], library: environment.library, l)
        #expect(open.canReplace)
    }

    @Test func aPartlyAppliedRouteNamesWhatIsNotRoutedAndWhereItGoes() async throws {
        let environment = try demoEnvironment()
        let routes = try await environment.routes.create([
            NewNetworkRoute(destinationKind: .address, address: "192.0.2.5/32", via: .direct),
        ])
        let l = Localizer(language: .english)
        let status = RuleStatus.partlyApplied(
            [AppliedRoute(network: IPNetwork("192.0.2.5")!, interfaceName: "utun4", gateway: nil)],
            unrouted: [UnroutedPart(network: IPNetwork("2001:db8::5")!, reason: .familyNotCarried, interfaceName: "en0")])
        let text = RoutePresentation.status(status, route: routes[0], library: environment.library, l)
        #expect(text.text == l(.routeStatusPartlyApplied))
        #expect(text.detail == l(.routeAppliedVia, "utun4") + ". " + l(.routePartlyFamily, "2001:db8::5", "en0"))
        #expect(text.status == .connecting)
        let shadowed = RuleStatus.partlyApplied(
            [AppliedRoute(network: IPNetwork("10.20.0.0/16")!, interfaceName: "utun4", gateway: nil)],
            unrouted: [UnroutedPart(network: IPNetwork("10.20.5.0/24")!, reason: .moreSpecificRoute, interfaceName: "en0")])
        #expect(RoutePresentation.status(shadowed, route: routes[0], library: environment.library, l).detail
            == l(.routeAppliedVia, "utun4") + ". " + l(.routePartlyMoreSpecific, "10.20.5.0/24", "en0"))
        let russian = Localizer(language: .russian)
        #expect(RoutePresentation.status(status, route: routes[0], library: environment.library, russian).text == "Применён частично")
    }

    @Test func anInterfaceThatOnlySharesARangeIsOfferedAndRememberedOnceConfirmed() async throws {
        let environment = try demoEnvironment()
        let tunnel = InterfaceIdentity(name: "utun7", kind: .vpn, displayName: "Lab tunnel",
                                       networks: [IPNetwork("10.66.0.0/16")!], addresses: [IPAddress("10.66.0.9")!])
        let routes = try await environment.routes.create([
            NewNetworkRoute(destinationKind: .address, address: "10.66.20.0/24", via: .interface, interface: RouteRules.saved(tunnel)),
        ])
        await environment.library.reload()
        let routing = environment.routing
        routing.start()
        await routing.turnOn(prompt: "")
        #expect(await eventually {
            if case .waitingForInterface(.unconfirmed) = routing.statuses[routes[0].id] { true } else { false }
        })
        let l = Localizer(language: .english)
        let text = RoutePresentation.status(routing.statuses[routes[0].id], route: routes[0], library: environment.library, l)
        #expect(text.offers.map(\.name) == ["utun6"])
        #expect(text.detail == l(.routeWaitingUnconfirmed, "Lab tunnel", "utun6 (10.66.0.4)"))
        #expect(!text.canReplace)

        await WindowModel(environment: environment).actions.useInterface(text.offers[0], forRoute: routes[0].id)
        let saved = try #require(environment.library.routes.first { $0.id == routes[0].id }?.interface)
        #expect(saved.alternates.map(\.name) == ["utun6"])
        #expect(saved.alternates.first?.addresses == ["10.66.0.4"])
        #expect(await eventually {
            if case .applied(let applied) = routing.statuses[routes[0].id] { applied.first?.interfaceName == "utun6" } else { false }
        })
        await routing.turnOff()
        routing.stop()
    }

    @Test func savedAlternatesAndAddressesRoundTrip() {
        let other = InterfaceIdentity(name: "utun6", kind: .vpn, networks: [IPNetwork("10.66.0.0/16")!], addresses: [IPAddress("10.66.0.4")!])
        let identity = InterfaceIdentity(name: "utun7", kind: .vpn, displayName: "Lab tunnel", networks: [IPNetwork("10.66.0.0/16")!],
                                         addresses: [IPAddress("10.66.0.9")!], alternates: [other])
        #expect(RouteRules.identity(from: RouteRules.saved(identity)) == identity)
    }

    @Test func instancesOnTheSameDataShareOneRouteLock() {
        let directory = URL(fileURLWithPath: "/tmp/termos-data", isDirectory: true)
        #expect(RouteSetup.lockURL(.directory(directory)) == directory.appendingPathComponent("Termos-routes.lock"))
        #expect(RouteSetup.lockURL(.sample) == nil)
        #expect(RoutePresentation.accessError(.heldByAnotherInstance, Localizer(language: .english))
            == Localizer(language: .english)(.routesErrorOtherInstance))
    }

    @Test func routesDemoIsADevelopmentOption() {
        #expect(LaunchOptions(arguments: ["--termos-routes-demo=on"], configuration: .debug).routesDemo == .on)
        #expect(LaunchOptions(arguments: ["--termos-routes-demo"], configuration: .debug).routesDemo == .off)
        #expect(LaunchOptions(arguments: ["--termos-routes-demo=on"], configuration: .release).routesDemo == nil)
        #expect(LaunchScreen(rawValue: "route-editor") == .routeEditor)
    }
}
