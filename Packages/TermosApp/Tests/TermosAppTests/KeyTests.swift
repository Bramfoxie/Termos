import Foundation
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Keys", .serialized, .removesDefaultsSuites)
struct KeyTests {
    @Test func aKeyNeedsAPrivateKey() async throws {
        let environment = try await makeEnvironment()
        let editor = KeyEditorModel(new: environment)
        editor.name = "deploy"
        #expect(await editor.save() == nil)
        #expect(editor.error(.key) == .secretRequired)
    }

    @Test func importsAKeyWithPassphrase() async throws {
        let environment = try await makeEnvironment()
        let editor = KeyEditorModel(new: environment)
        editor.name = "deploy key"
        await editor.importKey(text: try generateKey(passphrase: "open sesame"))
        guard case .imported(let info) = editor.keyState else {
            Issue.record("Key was not imported: \(editor.keyState)")
            return
        }
        #expect(info.isEncrypted)
        #expect(info.keyType == "ED25519")
        editor.passphrase = "open sesame"
        let saved = try #require(await editor.save())
        #expect(saved.hasPrivateKey)
        #expect(saved.hasPassphrase)
        #expect(try await environment.keys.privateKey(for: saved.id)?.contains("BEGIN OPENSSH PRIVATE KEY") == true)
        #expect(try await environment.keys.passphrase(for: saved.id) == "open sesame")
    }

    @Test func importsAKeyFromAFile() async throws {
        let environment = try await makeEnvironment()
        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("id_test")
        try generateKey().write(to: file, atomically: true, encoding: .utf8)
        let editor = KeyEditorModel(new: environment)
        await editor.importKey(from: file)
        guard case .imported(let info) = editor.keyState else {
            Issue.record("Key was not imported: \(editor.keyState)")
            return
        }
        #expect(!info.isEncrypted)
    }

    @Test func rejectsTextThatIsNotAKey() async throws {
        let environment = try await makeEnvironment()
        let editor = KeyEditorModel(new: environment)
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
        let editor = KeyEditorModel(new: environment)
        await editor.importKey(from: URL(fileURLWithPath: "/nonexistent/termos-key"))
        #expect(editor.keyState == .failed(.keyImportFailed))

        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let big = directory.appendingPathComponent("big")
        try Data(repeating: 0x41, count: StoreValidation.maxKeyBytes + 10).write(to: big)
        await editor.importKey(from: big)
        #expect(editor.keyState == .failed(.keyTooLarge))
    }

    @Test func editingKeepsTheKeyUnlessReplaced() async throws {
        let environment = try await makeEnvironment()
        let create = KeyEditorModel(new: environment)
        create.name = "admin"
        await create.importKey(text: try generateKey())
        let key = try #require(await create.save())
        let first = try await environment.keys.privateKey(for: key.id)

        let editor = KeyEditorModel(editing: key, environment: environment)
        #expect(editor.hasSavedKey)
        editor.name = "root"
        let renamed = try #require(await editor.save())
        #expect(renamed.name == "root")
        #expect(try await environment.keys.privateKey(for: key.id) == first)
    }

    @Test func replacingAKeyDropsTheOldPassphrase() async throws {
        let environment = try await makeEnvironment()
        let create = KeyEditorModel(new: environment)
        create.name = "k"
        await create.importKey(text: try generateKey(passphrase: "old pass"))
        create.passphrase = "old pass"
        let key = try #require(await create.save())

        let edit = KeyEditorModel(editing: key, environment: environment)
        await edit.importKey(text: try generateKey())
        let saved = try #require(await edit.save())
        #expect(!saved.hasPassphrase)
    }

    @Test func deletionListsHostsAndSetsThemToAsk() async throws {
        let environment = try await makeEnvironment()
        let key = try await addKey(environment, name: "shared")
        let a = try await addHost(environment, label: "a", username: "deploy", key: key.id)
        let b = try await addHost(environment, label: "b", username: "deploy", key: key.id)
        #expect(Set(KeysViewModel(environment: environment).hosts(using: key.id).map(\.id)) == [a.id, b.id])
        let l = Localizer(language: .russian)
        #expect(l(.deleteKeyMessageHosts, 2).hasPrefix("2 хоста"))

        let window = WindowModel(environment: environment)
        window.pendingDeletion = .key(key)
        await window.confirmDeletion()?.value
        #expect(environment.library.keys.isEmpty)
        #expect(environment.library.host(a.id)?.authMethod == .ask)
        #expect(environment.library.host(a.id)?.keyID == nil)
        #expect(environment.library.host(a.id)?.username == "deploy")
        await #expect(throws: StoreError.recordNotFound) { try await environment.keys.privateKey(for: key.id) }
    }
}

@MainActor
@Suite("Unused saved passwords", .removesDefaultsSuites)
struct SavedPasswordTests {
    @Test func aDetachedPasswordIsListedRevealedAndDeleted() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "old-nas", username: "admin", authMethod: .password, password: "kept")
        var edit = HostEdit(host)
        edit.authMethod = .ask
        edit.password = .detach
        _ = try await environment.hosts.update(host.id, edit)
        await environment.library.reload()

        let model = KeysViewModel(environment: environment)
        let entry = try #require(model.savedPasswords.first)
        #expect(entry.name == "old-nas" && entry.username == "admin" && entry.hasSecret)
        #expect(model.passwordCount == 1)

        let reveal = SecretRevealModel(owner: .savedPassword(entry.id), environment: environment)
        await reveal.copy(.password, reason: "test")
        #expect(reveal.lastCopied == .password)

        #expect(await LibraryActions(environment: environment).deleteSavedPassword(entry.id))
        #expect(environment.library.savedPasswords.isEmpty)
        #expect(try await environment.savedPasswords.list().isEmpty)
    }
}

@MainActor
@Suite("Reveal and copy", .removesDefaultsSuites)
struct SecretRevealTests {
    @Test func revealNeedsAuthenticationAndHidesAgain() async throws {
        let authenticator = FakeAuthenticator()
        let sleeper = GateSleeper()
        let environment = try await makeEnvironment(authenticator: authenticator, sleeper: sleeper)
        let host = try await addHost(environment, label: "ops", authMethod: .password, password: "pa55")
        let model = SecretRevealModel(owner: .host(host.id), environment: environment)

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
        let host = try await addHost(environment, label: "ops", authMethod: .password, password: "hunter2")
        let model = SecretRevealModel(owner: .host(host.id), environment: environment)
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
        let host = try await addHost(environment, label: "ops", authMethod: .password, password: "hunter2")
        let model = SecretRevealModel(owner: .host(host.id), environment: environment)
        await model.reveal(.password, reason: "test")
        #expect(model.state(.password) == .hidden)
    }

    @Test func failuresAreTyped() async throws {
        let authenticator = FakeAuthenticator(failing: .unavailable)
        let environment = try await makeEnvironment(authenticator: authenticator)
        let host = try await addHost(environment, label: "ops", authMethod: .password, password: "hunter2")
        let model = SecretRevealModel(owner: .host(host.id), environment: environment)
        await model.reveal(.password, reason: "test")
        #expect(model.state(.password) == .failed(.authenticationUnavailable))
        authenticator.fail(with: .failed)
        await model.reveal(.password, reason: "test")
        #expect(model.state(.password) == .failed(.authenticationFailed))
        authenticator.fail(with: nil)
        let key = SecretRevealModel(owner: .key(try await addKey(environment, name: "plain").id), environment: environment)
        await key.reveal(.passphrase, reason: "test")
        #expect(key.state(.passphrase) == .failed(.missing))
    }

    @Test func copyClearsTheClipboardAfterTheDelay() async throws {
        let pasteboard = FakePasteboard()
        let sleeper = GateSleeper()
        let authenticator = FakeAuthenticator()
        let environment = try await makeEnvironment(authenticator: authenticator, pasteboard: pasteboard, sleeper: sleeper)
        let host = try await addHost(environment, label: "ops", authMethod: .password, password: "copy-me")
        let model = SecretRevealModel(owner: .host(host.id), environment: environment)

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
        let host = try await addHost(environment, label: "ops", authMethod: .password, password: "copy-me")
        let model = SecretRevealModel(owner: .host(host.id), environment: environment)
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
        let host = try await addHost(environment, label: "ops", authMethod: .password, password: "shown")
        let model = SecretRevealModel(owner: .host(host.id), environment: environment)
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
