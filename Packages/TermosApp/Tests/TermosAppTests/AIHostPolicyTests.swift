import Foundation
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Agent host settings", .removesDefaultsSuites)
struct AIHostPolicyTests {
    @Test func theSettingsPaneChangesTheStoredPolicyOfAHost() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "api-eu-1")
        let model = AIAccessModel(environment: environment)

        await model.setVisible(true, host: host.id)
        await model.setConfirmation(.alwaysConfirm, host: host.id)
        await model.setTab(.off, host: host.id)

        let stored = try await environment.hosts.get(host.id)
        #expect(stored.aiVisible)
        #expect(stored.aiConfirmation == .alwaysConfirm)
        #expect(stored.aiTab == .off)
        #expect(environment.library.host(host.id)?.aiTab == .off)
        #expect(model.policyError == nil)
    }

    @Test func theKeyMainWindowOpensTheEditorThatSettingsAsksFor() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "api-eu-1")
        let first = WindowModel(environment: environment)
        let second = WindowModel(environment: environment)
        environment.sessions.registerWindow(first.id)
        environment.sessions.registerWindow(second.id)
        environment.quit.lastKeyWindow = second.id
        var opened = 0

        environment.hostEdits.ask(host.id, mainWindows: environment.sessions.windowIDs) { opened += 1 }
        #expect(!first.takeHostEditRequest())
        #expect(second.takeHostEditRequest())

        guard case .host(let editor) = second.sheet else {
            Issue.record("no host editor")
            return
        }
        #expect(editor.hostID == host.id && first.sheet == nil && opened == 0)
        #expect(environment.hostEdits.host == nil)

        // A sheet with unsaved input is not replaced.
        editor.label = "typed"
        environment.hostEdits.ask(host.id, mainWindows: environment.sessions.windowIDs) { opened += 1 }
        #expect(second.takeHostEditRequest())
        guard case .host(let kept) = second.sheet else { return }
        #expect(kept.label == "typed")
    }

    @Test func aMainWindowOpensWhenNoneIsThereToTakeTheRequest() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "api-eu-1")
        var opened = 0
        environment.hostEdits.ask(host.id, mainWindows: []) { opened += 1 }
        #expect(opened == 1)
        let window = WindowModel(environment: environment)
        #expect(window.takeHostEditRequest())
        #expect(window.sheet?.id != nil)
    }

    @Test func aFailedChangeShowsAnError() async throws {
        let environment = try await makeEnvironment()
        let model = AIAccessModel(environment: environment)
        await model.setVisible(true, host: UUID())
        #expect(model.policyError != nil)
    }

    @Test func searchMatchesTheNameOrTheAddress() async throws {
        let environment = try await makeEnvironment()
        try await addHost(environment, label: "api-eu-1", hostname: "10.0.4.12")
        try await addHost(environment, label: "nas", hostname: "192.168.1.40")
        let hosts = environment.library.hosts
        #expect(AIHostPolicySection.matching(hosts, " API ").map(\.label) == ["api-eu-1"])
        #expect(AIHostPolicySection.matching(hosts, "192.168").map(\.label) == ["nas"])
        #expect(AIHostPolicySection.matching(hosts, "").count == 2)
        #expect(AIHostPolicySection.matching(hosts, "db").isEmpty)
    }
}
