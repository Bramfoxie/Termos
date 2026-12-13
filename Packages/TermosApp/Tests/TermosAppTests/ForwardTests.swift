import Foundation
import TermosSession
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Forwards", .removesDefaultsSuites)
struct ForwardTests {
    @Test func createsALocalForward() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "api-eu-1")
        let editor = ForwardEditorModel(newIn: nil, environment: environment)
        #expect(editor.hostID == host.id)
        editor.name = "Postgres prod"
        editor.rules[0].listenPort = "15432"
        editor.rules[0].destinationHost = "10.0.6.20"
        editor.rules[0].destinationPort = "5432"
        editor.enabled = true
        let saved = try #require(await editor.save())
        #expect(saved.kind == .local)
        #expect(saved.rules.first?.listenPort == 15432)
        #expect(saved.rules.first?.destinationHost == "10.0.6.20")
        #expect(saved.enabled)
        let engine = environment.sessions.forwards
        #expect(await eventually { engine.state(of: saved.id) == .failed(.connection(.ssh(.missingTool(path: "termos-askpass")))) })
    }

    @Test func validatesRules() async throws {
        let environment = try await makeEnvironment()
        _ = try await addHost(environment, label: "h")
        let editor = ForwardEditorModel(newIn: nil, environment: environment)
        editor.name = ""
        editor.rules[0].listenPort = "0"
        editor.rules[0].bindAddress = "not an address"
        editor.rules[0].destinationHost = ""
        editor.rules[0].destinationPort = "x"
        #expect(await editor.save() == nil)
        let id = editor.rules[0].id
        #expect(editor.error(.name) == .emptyLabel)
        #expect(editor.ruleError(id, .listenPort) == .invalidPort)
        #expect(editor.ruleError(id, .bindAddress) == .invalidBindAddress)
        #expect(editor.ruleError(id, .destinationHost) == .incompleteRule)
        #expect(editor.ruleError(id, .destinationPort) == .invalidPort)

        editor.rules[0].listenPort = "8080"
        editor.name = "db"
        #expect(editor.ruleError(id, .listenPort) == nil)
        #expect(editor.error(.name) == nil)
        #expect(editor.ruleError(id, .destinationPort) == .invalidPort)
    }

    @Test func letsTheServerPickARemotePort() async throws {
        let environment = try await makeEnvironment()
        _ = try await addHost(environment, label: "h")
        let editor = ForwardEditorModel(newIn: nil, environment: environment)
        editor.name = "web"
        editor.kind = .remote
        editor.rules[0].listenPort = "0"
        editor.rules[0].destinationPort = "80"
        #expect(editor.validate() != nil)
        #expect(editor.ruleError(editor.rules[0].id, .listenPort) == nil)
        editor.kind = .local
        #expect(editor.validate() == nil)
        #expect(editor.ruleError(editor.rules[0].id, .listenPort) == .invalidPort)
        editor.kind = .remote
        let saved = try #require(await editor.save())
        let l = Localizer(language: .english)
        #expect(ForwardFormat.route(saved, library: environment.library, localizer: l).hasPrefix("h:auto "))
        let ruleID = try #require(saved.rules.first?.id)
        let active = ForwardState.active(ports: [ruleID: 40123], since: Date())
        #expect(ForwardFormat.route(saved, state: active, library: environment.library, localizer: l).hasPrefix("h:40123 "))
        #expect(ForwardEngine.isLoopback("127.0.0.1"))
        #expect(ForwardEngine.isLoopback(""))
        #expect(!ForwardEngine.isLoopback("0.0.0.0"))
    }

    @Test func rejectsDuplicateListenPorts() async throws {
        let environment = try await makeEnvironment()
        _ = try await addHost(environment, label: "h")
        let editor = ForwardEditorModel(newIn: nil, environment: environment)
        editor.name = "two"
        editor.rules[0].listenPort = "8080"
        editor.rules[0].destinationPort = "80"
        editor.addRule()
        #expect(editor.rules[1].listenPort == "8081")
        editor.rules[1].listenPort = "8080"
        editor.rules[1].destinationPort = "81"
        #expect(editor.validate() == nil)
        #expect(editor.ruleError(editor.rules[1].id, .listenPort) == .duplicateListenPort)
        editor.removeRule(editor.rules[1].id)
        #expect(editor.rules.count == 1)
        editor.removeRule(editor.rules[0].id)
        #expect(editor.rules.count == 1)
        #expect(editor.validate() != nil)
    }

    @Test func dynamicForwardsNeedNoDestination() async throws {
        let environment = try await makeEnvironment()
        _ = try await addHost(environment, label: "edge")
        let editor = ForwardEditorModel(newIn: nil, environment: environment)
        editor.name = "SOCKS"
        editor.kind = .dynamic
        editor.rules[0].listenPort = "1080"
        editor.rules[0].destinationHost = ""
        let saved = try #require(await editor.save())
        #expect(saved.kind == .dynamic)
        #expect(saved.rules.first?.destinationHost == nil)
    }

    @Test func remoteForwardRoundTripsThroughEdit() async throws {
        let environment = try await makeEnvironment()
        _ = try await addHost(environment, label: "relay")
        let editor = ForwardEditorModel(newIn: nil, environment: environment)
        editor.name = "Webhook relay"
        editor.kind = .remote
        editor.rules[0].listenPort = "8080"
        editor.rules[0].destinationPort = "4000"
        let saved = try #require(await editor.save())
        let edit = ForwardEditorModel(editing: saved, environment: environment)
        #expect(edit.kind == .remote)
        #expect(edit.rules.first?.destinationPort == "4000")
        edit.autoStart = .always
        edit.name = "Relay"
        let updated = try #require(await edit.save())
        #expect(updated.name == "Relay")
        #expect(updated.autoStart == .always)
        #expect(environment.library.forwards.count == 1)
    }

    @Test func noHostIsAnError() async throws {
        let environment = try await makeEnvironment()
        let editor = ForwardEditorModel(newIn: nil, environment: environment)
        editor.name = "x"
        editor.rules[0].listenPort = "1"
        editor.rules[0].destinationPort = "2"
        #expect(await editor.save() == nil)
        #expect(editor.error(.host) == .unknownHost)
    }

    @Test func enableToggleStartsAndStops() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "h")
        let forward = try await environment.forwards.create(NewForward(
            name: "f", hostID: host.id, kind: .local,
            rules: [ForwardRule(bindAddress: "127.0.0.1", listenPort: 9000, destinationHost: "localhost", destinationPort: 9000)]
        ))
        await environment.library.reload()
        let actions = LibraryActions(environment: environment)
        await actions.setForwardEnabled(true, forward: forward.id)
        #expect(environment.library.forwards.first?.enabled == true)
        let engine = environment.sessions.forwards
        #expect(engine.state(of: forward.id).isRunning)
        await actions.setForwardEnabled(false, forward: forward.id)
        #expect(engine.state(of: forward.id) == .inactive)
        await actions.setForwardEnabled(true, forward: forward.id)
        await actions.deleteForward(forward.id)
        #expect(await eventually { engine.states[forward.id] == nil })
    }

    @Test func foldersFiltersAndMoves() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "h")
        let folder = try await addFolder(environment, name: "Monitoring", kind: .forwards)
        let local = try await environment.forwards.create(NewForward(
            name: "local", hostID: host.id, kind: .local,
            rules: [ForwardRule(bindAddress: "127.0.0.1", listenPort: 3000, destinationHost: "localhost", destinationPort: 3000)]
        ))
        let socks = try await environment.forwards.create(NewForward(
            name: "socks", hostID: host.id, kind: .dynamic,
            rules: [ForwardRule(bindAddress: "127.0.0.1", listenPort: 1080, destinationHost: nil, destinationPort: nil)]
        ))
        await environment.library.reload()
        let model = ForwardsViewModel(environment: environment)
        #expect(model.sections.count == 2)
        #expect(model.sections.first?.forwards.count == 2)
        model.filter = .dynamic
        #expect(model.filtered.map(\.id) == [socks.id])
        #expect(model.count(.local) == 1)

        let actions = LibraryActions(environment: environment)
        await actions.moveForward(local.id, toFolder: folder.id)
        model.filter = .all
        #expect(model.sections.last?.forwards.map(\.id) == [local.id])
        let copy = try #require(await actions.duplicateForward(socks, name: "socks copy"))
        #expect(copy.kind == .dynamic)
        await actions.moveForward(copy.id, before: socks.id, visible: [socks.id, copy.id])
        #expect(environment.library.forwards.filter { $0.folderID == nil }.map(\.id) == [copy.id, socks.id])
        #expect(await actions.deleteForward(copy.id))
        #expect(environment.library.forwards.count == 2)
    }

    @Test func deletingAHostAsksAboutItsForwards() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "h")
        _ = try await environment.forwards.create(NewForward(
            name: "f", hostID: host.id, kind: .local,
            rules: [ForwardRule(bindAddress: "127.0.0.1", listenPort: 9000, destinationHost: "localhost", destinationPort: 9000)]
        ))
        await environment.library.reload()
        let l = Localizer(language: .english)
        let count = environment.library.forwards.filter { $0.hostID == host.id }.count
        #expect(l(.deleteHostMessageForwards, count) == "The host is removed together with 1 forward that goes through it.")
    }
}
