import Foundation
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Denied secret access", .serialized, .removesDefaultsSuites)
struct SecretAccessDeniedTests {
    @Test func deniedRevealIsTypedAndKeepsTheSecret() async throws {
        let secrets = ScriptedSecretStore()
        let environment = try AppEnvironment.inMemory(defaults: makeDefaults(), secretStore: secrets, authenticator: FakeAuthenticator(), sleeper: GateSleeper())
        await environment.start()
        let host = try await addHost(environment, label: "ops", username: "ops", authMethod: .password, password: "pa55")
        let model = SecretRevealModel(owner: .host(host.id), environment: environment)
        secrets.failLoads(with: .secretAccessDenied)
        await model.reveal(.password, reason: "test")
        #expect(model.state(.password) == .failed(.accessDenied))
        #expect(secrets.deleteCount == 0)
        #expect(secrets.saveCount == 1)
        secrets.failLoads(with: nil)
        let retry = Task { await model.reveal(.password, reason: "test") }
        #expect(await settle { model.revealedValue(.password) == "pa55" })
        model.hide(.password)
        retry.cancel()
    }

    @Test func missingAndDeniedSecretsAreToldApart() async throws {
        let secrets = ScriptedSecretStore()
        let environment = try AppEnvironment.inMemory(defaults: makeDefaults(), secretStore: secrets, authenticator: FakeAuthenticator(), sleeper: GateSleeper())
        let host = try await addHost(environment, label: "ops", username: "ops", authMethod: .password, password: "hunter2")
        let model = SecretRevealModel(owner: .host(host.id), environment: environment)
        secrets.failLoads(with: .secretAccessDenied)
        await #expect(throws: StoreError.secretAccessDenied) { try await environment.hosts.password(for: host.id) }
        secrets.failLoads(with: nil)
        for ref in try secrets.listReferences() { try secrets.delete(ref) }
        await #expect(throws: StoreError.secretMissing) { try await environment.hosts.password(for: host.id) }
        await model.reveal(.password, reason: "test")
        #expect(model.state(.password) == .failed(.missing))
    }

    @Test func deniedTokenReadIsTypedAndKeepsTheToken() async throws {
        let tokens = ScriptedSecretStore()
        let environment = try AppEnvironment.inMemory(defaults: makeDefaults(), tokenStore: tokens, authenticator: FakeAuthenticator(), sleeper: GateSleeper())
        let model = AIAccessModel(environment: environment)
        let first = try await environment.aiAccess.loadToken()
        #expect(tokens.saveCount == 1)
        tokens.failLoads(with: .secretAccessDenied)
        await model.copyToken(reason: "test")
        #expect(model.token == .failed(.accessDenied))
        #expect(tokens.saveCount == 1)
        #expect(tokens.deleteCount == 0)
        tokens.failLoads(with: nil)
        #expect(try await environment.aiAccess.loadToken() == first)
        #expect(tokens.saveCount == 1)
    }

    @Test func deniedTokenReadStopsTheServerAndRetryStartsIt() async throws {
        let tokens = ScriptedSecretStore()
        let environment = try AppEnvironment.inMemory(defaults: makeDefaults(), tokenStore: tokens, authenticator: FakeAuthenticator(), sleeper: GateSleeper())
        let model = AIAccessModel(environment: environment)
        _ = try await environment.aiAccess.loadToken()
        tokens.failLoads(with: .secretAccessDenied)
        await model.setPort(try freeLoopbackPort())
        await model.setEnabled(true)
        #expect(environment.aiAccess.serverState == .failed(.tokenAccessDenied))
        tokens.failLoads(with: nil)
        await model.retryServer()
        guard case .running = environment.aiAccess.serverState else {
            Issue.record("server state \(environment.aiAccess.serverState)")
            return
        }
        await model.setEnabled(false)
        #expect(tokens.saveCount == 1)
    }
}
