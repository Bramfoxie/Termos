import Foundation
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Identities", .serialized, .removesDefaultsSuites)
struct IdentityTests {
    @Test func createsAPasswordIdentity() async throws {
        let environment = try await makeEnvironment()
        let editor = IdentityEditorModel(new: environment)
        editor.kind = .password
        editor.name = "ops"
        editor.username = "ops"
        #expect(await editor.save() == nil)
        #expect(editor.error(.password) == .secretRequired)
        editor.password = "s3cret"
        let saved = try #require(await editor.save())
        #expect(saved.kind == .password)
        #expect(saved.hasSecret)
        #expect(try await environment.identities.password(for: saved.id) == "s3cret")
    }

    @Test func passwordIdentityCanAskEveryTime() async throws {
        let environment = try await makeEnvironment()
        let editor = IdentityEditorModel(new: environment)
        editor.kind = .password
        editor.name = "ops"
        editor.username = "ops"
        editor.asksEveryTime = true
        let saved = try #require(await editor.save())
        #expect(saved.kind == .password)
        #expect(!saved.hasSecret)

        let reopened = IdentityEditorModel(editing: saved, environment: environment)
        #expect(reopened.asksEveryTime)
        reopened.asksEveryTime = false
        #expect(await reopened.save() == nil)
        #expect(reopened.error(.password) == .secretRequired)
        reopened.password = "s3cret"
        let withPassword = try #require(await reopened.save())
        #expect(withPassword.hasSecret)

        let again = IdentityEditorModel(editing: withPassword, environment: environment)
        #expect(!again.asksEveryTime)
        again.asksEveryTime = true
        let cleared = try #require(await again.save())
        #expect(!cleared.hasSecret)
        #expect(try await environment.identities.password(for: cleared.id) == nil)
    }

    @Test func importsAKeyWithPassphrase() async throws {
        let environment = try await makeEnvironment()
        let editor = IdentityEditorModel(new: environment)
        editor.name = "deploy key"
        editor.username = "deploy"
        editor.kind = .key
        await editor.importKey(text: try generateKey(passphrase: "open sesame"))
        guard case .imported(let info) = editor.keyState else {
            Issue.record("Key was not imported: \(editor.keyState)")
            return
        }
        #expect(info.isEncrypted)
        #expect(info.keyType == "ED25519")
        editor.passphrase = "open sesame"
        let saved = try #require(await editor.save())
        #expect(saved.hasSecret)
        #expect(saved.hasPassphrase)
        #expect(try await environment.identities.privateKey(for: saved.id)?.contains("BEGIN OPENSSH PRIVATE KEY") == true)
        #expect(try await environment.identities.passphrase(for: saved.id) == "open sesame")
    }

    @Test func importsAKeyFromAFile() async throws {
        let environment = try await makeEnvironment()
        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("id_test")
        try generateKey().write(to: file, atomically: true, encoding: .utf8)
        let editor = IdentityEditorModel(new: environment)
        await editor.importKey(from: file)
        guard case .imported(let info) = editor.keyState else {
            Issue.record("Key was not imported: \(editor.keyState)")
            return
        }
        #expect(!info.isEncrypted)
    }

    @Test func rejectsTextThatIsNotAKey() async throws {
        let environment = try await makeEnvironment()
        let editor = IdentityEditorModel(new: environment)
        editor.name = "bad"
        await editor.importKey(text: "-----BEGIN NONSENSE-----\nhello\n-----END NONSENSE-----\n")
        guard case .failed = editor.keyState else {
            Issue.record("Garbage was accepted: \(editor.keyState)")
            return
        }
        #expect(editor.error(.key) != nil)
        #expect(await editor.save() == nil)
        editor.clearImportedKey()
        #expect(editor.keyState == .empty)
    }

    @Test func rejectsMissingAndOversizedFiles() async throws {
        let environment = try await makeEnvironment()
        let editor = IdentityEditorModel(new: environment)
        await editor.importKey(from: URL(fileURLWithPath: "/nonexistent/termos-key"))
        #expect(editor.keyState == .failed(.keyImportFailed))

        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let big = directory.appendingPathComponent("big")
        try Data(repeating: 0x41, count: StoreValidation.maxKeyBytes + 10).write(to: big)
        await editor.importKey(from: big)
        #expect(editor.keyState == .failed(.keyTooLarge))
    }

    @Test func editingKeepsSecretsUnlessReplaced() async throws {
        let environment = try await makeEnvironment()
        let identity = try await addPasswordIdentity(environment, name: "admin", username: "admin", password: "first")
        let editor = IdentityEditorModel(editing: identity, environment: environment)
        #expect(editor.hasSavedSecret)
        editor.username = "root"
        _ = try #require(await editor.save())
        #expect(try await environment.identities.password(for: identity.id) == "first")

        let second = IdentityEditorModel(editing: try #require(environment.library.identity(identity.id)), environment: environment)
        second.password = "second"
        _ = try #require(await second.save())
        #expect(try await environment.identities.password(for: identity.id) == "second")

        let agent = IdentityEditorModel(editing: try #require(environment.library.identity(identity.id)), environment: environment)
        agent.kind = .agent
        let saved = try #require(await agent.save())
        #expect(saved.kind == .agent)
        #expect(!saved.hasSecret)
    }

    @Test func replacingAKeyDropsTheOldPassphrase() async throws {
        let environment = try await makeEnvironment()
        let create = IdentityEditorModel(new: environment)
        create.name = "k"
        await create.importKey(text: try generateKey(passphrase: "old pass"))
        create.passphrase = "old pass"
        let identity = try #require(await create.save())

        let edit = IdentityEditorModel(editing: identity, environment: environment)
        await edit.importKey(text: try generateKey())
        let saved = try #require(await edit.save())
        #expect(!saved.hasPassphrase)
    }

    @Test func deletionListsHostsAndDetachesThem() async throws {
        let environment = try await makeEnvironment()
        let identity = try await addPasswordIdentity(environment, name: "shared", username: "deploy")
        let a = try await addHost(environment, label: "a", identity: identity.id)
        let b = try await addHost(environment, label: "b", identity: identity.id)
        #expect(Set(IdentitiesViewModel(environment: environment).hosts(using: identity.id).map(\.id)) == [a.id, b.id])
        let l = Localizer(language: .russian)
        #expect(l(.deleteIdentityMessageHosts, 2).hasPrefix("2 хоста"))

        let window = WindowModel(environment: environment)
        window.pendingDeletion = .identity(identity)
        await window.confirmDeletion()
        #expect(environment.library.identities.isEmpty)
        #expect(environment.library.host(a.id)?.identityID == nil)
        await #expect(throws: StoreError.recordNotFound) { try await environment.identities.password(for: identity.id) }
    }
}

@MainActor
@Suite("Reveal and copy", .removesDefaultsSuites)
struct SecretRevealTests {
    @Test func revealNeedsAuthenticationAndHidesAgain() async throws {
        let authenticator = FakeAuthenticator()
        let sleeper = GateSleeper()
        let environment = try await makeEnvironment(authenticator: authenticator, sleeper: sleeper)
        let identity = try await addPasswordIdentity(environment, name: "ops", username: "ops", password: "pa55")
        let model = SecretRevealModel(identity: identity.id, environment: environment)

        let reveal = Task { await model.reveal(.password, reason: "test") }
        #expect(await settle { model.revealedValue(.password) == "pa55" })
        #expect(authenticator.requests == 1)
        #expect(await settle { await sleeper.requested.contains(SecretRevealModel.revealDuration) })
        await sleeper.releaseAll()
        await reveal.value
        #expect(model.state(.password) == .hidden)
    }

    @Test func toggleHidesAShownSecret() async throws {
        let sleeper = GateSleeper()
        let environment = try await makeEnvironment(sleeper: sleeper)
        let identity = try await addPasswordIdentity(environment, name: "ops", username: "ops")
        let model = SecretRevealModel(identity: identity.id, environment: environment)
        let reveal = Task { await model.toggle(.password, reason: "test") }
        #expect(await settle { model.isRevealed(.password) })
        await model.toggle(.password, reason: "test")
        #expect(model.state(.password) == .hidden)
        await sleeper.releaseAll()
        await reveal.value
        #expect(model.state(.password) == .hidden)
    }

    @Test func cancelledAuthenticationStaysHidden() async throws {
        let authenticator = FakeAuthenticator(failing: .cancelled)
        let environment = try await makeEnvironment(authenticator: authenticator)
        let identity = try await addPasswordIdentity(environment, name: "ops", username: "ops")
        let model = SecretRevealModel(identity: identity.id, environment: environment)
        await model.reveal(.password, reason: "test")
        #expect(model.state(.password) == .hidden)
    }

    @Test func failuresAreTyped() async throws {
        let authenticator = FakeAuthenticator(failing: .unavailable)
        let environment = try await makeEnvironment(authenticator: authenticator)
        let identity = try await addPasswordIdentity(environment, name: "ops", username: "ops")
        let model = SecretRevealModel(identity: identity.id, environment: environment)
        await model.reveal(.password, reason: "test")
        #expect(model.state(.password) == .failed(.authenticationUnavailable))
        authenticator.fail(with: .failed)
        await model.reveal(.password, reason: "test")
        #expect(model.state(.password) == .failed(.authenticationFailed))
        authenticator.fail(with: nil)
        await model.reveal(.passphrase, reason: "test")
        #expect(model.state(.passphrase) == .failed(.missing))
    }

    @Test func copyClearsTheClipboardAfterTheDelay() async throws {
        let pasteboard = FakePasteboard()
        let sleeper = GateSleeper()
        let authenticator = FakeAuthenticator()
        let environment = try await makeEnvironment(authenticator: authenticator, pasteboard: pasteboard, sleeper: sleeper)
        let identity = try await addPasswordIdentity(environment, name: "ops", username: "ops", password: "copy-me")
        let model = SecretRevealModel(identity: identity.id, environment: environment)

        await model.copy(.password, reason: "test")
        #expect(authenticator.requests == 1)
        #expect(pasteboard.contents == "copy-me")
        #expect(model.lastCopied == .password)
        #expect(model.state(.password) == .hidden)
        #expect(await settle { await sleeper.requested.contains(ClipboardGuard.clearDelay) })
        await sleeper.releaseAll()
        #expect(await settle { pasteboard.contents == nil })
        #expect(await settle { !environment.clipboard.pendingClear })
    }

    @Test func copyKeepsWhatAnotherAppCopied() async throws {
        let pasteboard = FakePasteboard()
        let sleeper = GateSleeper()
        let environment = try await makeEnvironment(pasteboard: pasteboard, sleeper: sleeper)
        let identity = try await addPasswordIdentity(environment, name: "ops", username: "ops", password: "copy-me")
        let model = SecretRevealModel(identity: identity.id, environment: environment)
        await model.copy(.password, reason: "test")
        #expect(await settle { await sleeper.pending == 1 })
        pasteboard.simulateExternalCopy("something else")
        await sleeper.releaseAll()
        #expect(await settle { !environment.clipboard.pendingClear })
        #expect(pasteboard.contents == "something else")
    }

    @Test func copyOfAShownSecretSkipsAuthentication() async throws {
        let authenticator = FakeAuthenticator()
        let sleeper = GateSleeper()
        let pasteboard = FakePasteboard()
        let environment = try await makeEnvironment(authenticator: authenticator, pasteboard: pasteboard, sleeper: sleeper)
        let identity = try await addPasswordIdentity(environment, name: "ops", username: "ops", password: "shown")
        let model = SecretRevealModel(identity: identity.id, environment: environment)
        let reveal = Task { await model.reveal(.password, reason: "test") }
        #expect(await settle { model.isRevealed(.password) })
        await model.copy(.password, reason: "test")
        #expect(authenticator.requests == 1)
        #expect(pasteboard.contents == "shown")
        model.hideAll()
        await sleeper.releaseAll()
        await reveal.value
    }
}

@MainActor
@Suite("AI access", .removesDefaultsSuites)
struct AIAccessTests {
    @Test func tokenIsCreatedOnceAndRegenerated() async throws {
        let environment = try await makeEnvironment()
        let model = AIAccessSettingsModel(environment: environment)
        model.loadToken()
        guard case .loaded(let first) = model.token else {
            Issue.record("No token")
            return
        }
        #expect(first.count >= 32)
        model.loadToken()
        #expect(model.token == .loaded(first))
        await model.regenerateToken()
        guard case .loaded(let second) = model.token else {
            Issue.record("No token after regenerate")
            return
        }
        #expect(second != first)
        let config = try #require(model.clientConfiguration)
        #expect(config.contains(second))
        #expect(config.contains("127.0.0.1:\(environment.settings.aiPort)"))
        let json = try JSONSerialization.jsonObject(with: Data(config.utf8))
        #expect(json is [String: Any])
    }

    @Test func copyTokenUsesTheClipboardGuard() async throws {
        let pasteboard = FakePasteboard()
        let environment = try await makeEnvironment(pasteboard: pasteboard)
        let model = AIAccessSettingsModel(environment: environment)
        model.loadToken()
        model.copyToken()
        guard case .loaded(let token) = model.token else {
            Issue.record("No token")
            return
        }
        #expect(pasteboard.contents == token)
        #expect(environment.clipboard.pendingClear)
    }
}
