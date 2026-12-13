import Foundation
import TermosStore
import Testing

@testable import TermosApp

@Suite("Quick connect parsing")
struct QuickConnectParsingTests {
    @Test(arguments: [
        ("example.com", nil, "example.com", nil),
        ("deploy@10.0.4.12", "deploy", "10.0.4.12", nil),
        ("deploy@10.0.4.12:2222", "deploy", "10.0.4.12", 2222),
        ("host.local:22", nil, "host.local", 22),
        ("ssh://root@edge.example.com:2200", "root", "edge.example.com", 2200),
        ("[fe80::1]:2022", nil, "fe80::1", 2022),
        ("admin@[2001:db8::5]", "admin", "2001:db8::5", nil),
        ("  ops@nas  ", "ops", "nas", nil),
    ] as [(String, String?, String, Int?)])
    func parsesAddresses(text: String, user: String?, host: String, port: Int?) throws {
        let address = try #require(QuickConnectAddress.parse(text))
        #expect(address.user == user)
        #expect(address.host == host)
        #expect(address.port == port)
    }

    @Test(arguments: ["", "   ", "@host", "user@", "host:", "host:0", "host:70000", "host:abc", "two words", "user@host:22:33"])
    func rejectsInvalidText(text: String) {
        #expect(QuickConnectAddress.parse(text) == nil)
    }

    @Test func displayStringRoundTrips() throws {
        let address = try #require(QuickConnectAddress.parse("deploy@10.0.4.12:2222"))
        #expect(address.displayString == "deploy@10.0.4.12:2222")
        #expect(QuickConnectAddress.parse(address.displayString) == address)
        let v6 = try #require(QuickConnectAddress.parse("[fe80::1]:2022"))
        #expect(v6.displayString == "[fe80::1]:2022")
    }
}

@MainActor
@Suite("Quick connect suggestions", .removesDefaultsSuites)
struct QuickConnectModelTests {
    @Test func searchesByNameAddressAndUser() async throws {
        let environment = try await makeEnvironment()
        let ops = try await addPasswordIdentity(environment, name: "ops", username: "ops")
        let api = try await addHost(environment, label: "api-eu-1", hostname: "10.0.4.12")
        let grafana = try await addHost(environment, label: "grafana", hostname: "metrics.example.com", identity: ops.id)
        let model = QuickConnectModel(environment: environment)

        model.text = "api"
        #expect(model.matchingHosts.map(\.id) == [api.id])
        model.text = "metrics"
        #expect(model.matchingHosts.map(\.id) == [grafana.id])
        model.text = "ops"
        #expect(model.matchingHosts.map(\.id) == [grafana.id])
        model.text = "GRAF"
        #expect(model.matchingHosts.map(\.id) == [grafana.id])
        model.text = "ops@metrics"
        #expect(model.matchingHosts.map(\.id) == [grafana.id])
    }

    @Test func offersConnectAndSaveForNewAddresses() async throws {
        let environment = try await makeEnvironment()
        let model = QuickConnectModel(environment: environment)
        model.text = "deploy@203.0.113.9:2222"
        let address = QuickConnectAddress(user: "deploy", host: "203.0.113.9", port: 2222)
        #expect(model.suggestions == [.connect(address), .save(address)])
        #expect(model.action() == .connect(.address(address)))
        model.moveHighlight(by: 1)
        #expect(model.action() == .saveAsHost(address))
        model.moveHighlight(by: 1)
        #expect(model.highlighted == 0)
        model.moveHighlight(by: -1)
        #expect(model.highlighted == 1)
    }

    @Test func exactSavedHostSuppressesSave() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "nas", hostname: "192.168.1.40")
        let model = QuickConnectModel(environment: environment)
        model.text = "192.168.1.40"
        #expect(model.suggestions == [.host(host.id)])
        #expect(model.action() == .connect(.host(host.id)))
        model.reset()
        #expect(model.suggestions.isEmpty)
    }

    @Test func savingAnAddressPrefillsTheEditor() async throws {
        let environment = try await makeEnvironment()
        let deploy = try await addPasswordIdentity(environment, name: "deploy key", username: "deploy")
        let known = HostEditorModel(newIn: nil, address: QuickConnectAddress(user: "deploy", host: "10.1.1.1", port: 2200), environment: environment)
        #expect(known.hostname == "10.1.1.1")
        #expect(known.portText == "2200")
        #expect(known.identityID == deploy.id)
        #expect(known.usernameOverride.isEmpty)
        let unknown = HostEditorModel(newIn: nil, address: QuickConnectAddress(user: "guest", host: "10.1.1.2", port: nil), environment: environment)
        #expect(unknown.identityID == nil)
        #expect(unknown.usernameOverride == "guest")
        #expect(unknown.portText == "22")
    }
}

@Suite("Ordering")
struct OrderingTests {
    let ids = (0..<6).map { _ in UUID() }

    @Test func movesWithinTheFullList() {
        let all = ids
        let order = Ordering.move(ids[4], before: ids[1], visible: all, all: all)
        #expect(order == [ids[0], ids[4], ids[1], ids[2], ids[3], ids[5]])
        #expect(Ordering.move(ids[1], before: nil, visible: all, all: all)?.last == ids[1])
        #expect(Ordering.move(ids[1], before: ids[1], visible: all, all: all) == nil)
        #expect(Ordering.move(ids[0], before: ids[1], visible: all, all: all) == nil)
    }

    @Test func filteredMovesKeepOthersInPlace() {
        let visible = [ids[1], ids[3], ids[5]]
        let order = Ordering.move(ids[5], before: ids[1], visible: visible, all: ids)
        #expect(order == [ids[0], ids[5], ids[2], ids[1], ids[4], ids[3]])
    }

    @Test func stepsUpAndDown() {
        let visible = [ids[1], ids[3], ids[5]]
        #expect(Ordering.step(ids[3], by: -1, visible: visible, all: ids) == [ids[0], ids[3], ids[2], ids[1], ids[4], ids[5]])
        #expect(Ordering.step(ids[5], by: 1, visible: visible, all: ids) == nil)
        #expect(Ordering.step(ids[1], by: -1, visible: visible, all: ids) == nil)
    }
}
