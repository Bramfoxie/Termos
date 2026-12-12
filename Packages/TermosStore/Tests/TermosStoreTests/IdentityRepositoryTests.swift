import Foundation
import Testing

@testable import TermosStore

private func keyInput() -> SecretInput {
    SecretInput(value: "private-key-material", keyInfo: ImportedKey(
        isEncrypted: false, keyType: "ED25519", fingerprint: "SHA256:abc"))
}

@Test @MainActor func identityPasswordRoundTrip() throws {
    let fixture = try StoreFixture()
    let created = try fixture.identities.create(NewIdentity(
        name: "ops", username: "deploy", kind: .password, secret: SecretInput(value: "s3cret")))
    #expect(created.hasSecret)
    #expect(!created.hasPassphrase)
    let credentials = try fixture.identities.credentials(for: created.id)
    #expect(credentials.password == "s3cret")
    #expect(credentials.privateKey == nil)
    #expect(try fixture.identities.password(for: created.id) == "s3cret")
    #expect(try fixture.identities.privateKey(for: created.id) == nil)
}

@Test @MainActor func identityKeyRoundTrip() throws {
    let fixture = try StoreFixture()
    let created = try fixture.identities.create(NewIdentity(
        name: "laptop", username: "root", kind: .key,
        secret: keyInput(), passphrase: "phrase"))
    #expect(created.keyType == "ED25519")
    #expect(created.publicKeyFingerprint == "SHA256:abc")
    let credentials = try fixture.identities.credentials(for: created.id)
    #expect(credentials.privateKey == "private-key-material")
    #expect(credentials.passphrase == "phrase")
    #expect(credentials.password == nil)
    #expect(try fixture.identities.privateKey(for: created.id) == "private-key-material")
    #expect(try fixture.identities.passphrase(for: created.id) == "phrase")
}

@Test @MainActor func identityAgentHoldsNoSecrets() throws {
    let fixture = try StoreFixture()
    let created = try fixture.identities.create(NewIdentity(name: "agent", username: "dev", kind: .agent))
    let credentials = try fixture.identities.credentials(for: created.id)
    #expect(credentials.password == nil)
    #expect(credentials.privateKey == nil)
    #expect(throws: StoreError.secretNotAllowed) {
        try fixture.identities.create(NewIdentity(
            name: "bad", kind: .agent, secret: SecretInput(value: "x")))
    }
}

@Test @MainActor func identityEnforcesKindRules() throws {
    let fixture = try StoreFixture()
    #expect(throws: StoreError.secretRequired) {
        try fixture.identities.create(NewIdentity(name: "nopass", kind: .password))
    }
    #expect(throws: StoreError.passphraseNotAllowed) {
        try fixture.identities.create(NewIdentity(
            name: "passphrase", kind: .password,
            secret: SecretInput(value: "x"), passphrase: "y"))
    }
    #expect(throws: StoreError.secretRequired) {
        try fixture.identities.create(NewIdentity(name: "nokey", kind: .key))
    }
    #expect(throws: StoreError.keyInfoRequired) {
        try fixture.identities.create(NewIdentity(
            name: "noinfo", kind: .key, secret: SecretInput(value: "key-bytes")))
    }
}

@Test @MainActor func identityUpdateRotatesSecrets() throws {
    let fixture = try StoreFixture()
    let created = try fixture.identities.create(NewIdentity(
        name: "ops", kind: .password, secret: SecretInput(value: "old")))
    let updated = try fixture.identities.update(created.id, IdentityEdit(
        name: "ops", kind: .password, secret: .set(SecretInput(value: "new"))))
    #expect(updated.hasSecret)
    #expect(try fixture.identities.password(for: created.id) == "new")
    #expect(try fixture.secrets.listReferences().count == 1)
}

@Test @MainActor func identityDeleteRemovesSecrets() throws {
    let fixture = try StoreFixture()
    let first = try fixture.identities.create(NewIdentity(
        name: "a", kind: .key, secret: keyInput(), passphrase: "phrase"))
    let second = try fixture.identities.create(NewIdentity(
        name: "b", kind: .password, secret: SecretInput(value: "pw")))
    #expect(try fixture.secrets.listReferences().count == 3)
    try fixture.identities.delete(first.id)
    #expect(try fixture.secrets.listReferences().count == 1)
    #expect(throws: StoreError.recordNotFound) { try fixture.identities.get(first.id) }
    #expect(try fixture.identities.password(for: second.id) == "pw")
}

@Test @MainActor func identityCreateRollsBackOnRecordSaveFailure() throws {
    let fixture = try StoreFixture()
    let fixedID = UUID()
    _ = try fixture.identities.create(NewIdentity(
        id: fixedID, name: "first", kind: .password, secret: SecretInput(value: "pw")))
    #expect(throws: StoreError.self) {
        try fixture.identities.create(NewIdentity(
            id: fixedID, name: "second", kind: .password, secret: SecretInput(value: "staged")))
    }
    #expect(try fixture.identities.list().count == 1)
    #expect(try fixture.secrets.listReferences().count == 1)
    #expect(try fixture.identities.password(for: fixedID) == "pw")
}

@Test @MainActor func identityCreateFailsWithFailingSecretStore() throws {
    let container = try makeStoreContainer(inMemory: true)
    let failing = LiveIdentityRepository(container: container, secretStore: FailingSecretStore())
    #expect(throws: StoreError.secretWriteFailed) {
        try failing.create(NewIdentity(name: "x", kind: .password, secret: SecretInput(value: "pw")))
    }
    #expect(try failing.list().isEmpty)
}

@Test @MainActor func identityCredentialsRequireStoredSecrets() throws {
    let secrets = InMemorySecretStore()
    let fixture = try StoreFixture(secrets: secrets)
    let created = try fixture.identities.create(NewIdentity(
        name: "ops", kind: .password, secret: SecretInput(value: "pw")))
    let refs = try secrets.listReferences()
    #expect(refs.count == 1)
    secrets.delete(refs.first!)
    #expect(throws: StoreError.secretMissing) { try fixture.identities.credentials(for: created.id) }
    #expect(throws: StoreError.recordNotFound) { try fixture.identities.credentials(for: UUID()) }
}

@Test @MainActor func identityReconciliationRemovesOrphans() throws {
    let fixture = try StoreFixture()
    let kept = try fixture.identities.create(NewIdentity(
        name: "kept", kind: .password, secret: SecretInput(value: "pw")))
    let orphan = UUID()
    try fixture.secrets.save("orphan", ref: orphan)
    #expect(try fixture.identities.reconcileOrphanSecrets() == 1)
    #expect(try fixture.secrets.listReferences().count == 1)
    #expect(try fixture.identities.password(for: kept.id) == "pw")
    #expect(try fixture.identities.reconcileOrphanSecrets() == 0)
}
