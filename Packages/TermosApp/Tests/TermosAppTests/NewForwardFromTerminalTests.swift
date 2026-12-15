import Testing

@testable import TermosApp

@MainActor
@Suite("New forward from a terminal tab", .removesDefaultsSuites)
struct NewForwardFromTerminalTests {
    @Test func newForwardLeavesTheTerminalForTheForwardsScreen() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "api-eu-1")
        let window = WindowModel(environment: environment)
        window.openSession(.host(host.id))
        #expect(window.showsTerminal)
        window.newForward()
        #expect(!window.showsTerminal)
        #expect(window.selection == .forwards)
        #expect(window.forwardEditor != nil)
        #expect(window.tabs.count == 1)
        await environment.sessions.shutdown(deadline: .seconds(1))
    }
}
