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
