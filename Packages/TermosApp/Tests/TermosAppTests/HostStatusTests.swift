import Foundation
import TermosDesign
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Host status", .removesDefaultsSuites)
struct HostStatusTests {
    @Test func aHostWithAnOpenSessionIsNotIdle() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "api-eu-1")
        let other = try await addHost(environment, label: "nas")
        let l = Localizer(language: .english)
        #expect(HostStatus(host: host.id, environment: environment, localizer: l).status == .idle)

        let window = WindowModel(environment: environment)
        window.openSession(.host(host.id))
        #expect(HostStatus(host: host.id, environment: environment, localizer: l).status == .connecting)
        #expect(HostStatus(host: other.id, environment: environment, localizer: l).status == .idle)

        await environment.sessions.shutdown(deadline: .seconds(1))
        #expect(HostStatus(host: host.id, environment: environment, localizer: l).status == .idle)
    }

    @Test func aFailedSessionShowsAsFailed() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "api-eu-1")
        let window = WindowModel(environment: environment)
        window.openSession(.host(host.id))
        #expect(await eventually {
            HostStatus(host: host.id, environment: environment, localizer: Localizer(language: .english)).status == .failed
        })
    }
}
