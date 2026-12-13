import Foundation
import SwiftData
import Testing

@testable import TermosStore

private func keyInput() -> SecretInput {
    SecretInput.privateKey(text: "private-key-material", keyInfo: ImportedKey(
        isEncrypted: false, keyType: "ED25519", fingerprint: "SHA256:abc"))
}

@Test func identityPasswordRoundTrip() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.identities.create(NewIdentity(
        name: "ops", username: "deploy", kind: .password, secret: SecretInput.password("s3cret")))
    #expect(created.hasSecret)
    #expect(!created.hasPassphrase)
    let credentials = try await fixture.identities.credentials(for: created.id)
    #expect(credentials.password == "s3cret")
    #expect(credentials.privateKey == nil)
    #expect(try await fixture.identities.password(for: created.id) == "s3cret")
    #expect(try await fixture.identities.privateKey(for: created.id) == nil)
}

@Test func identityKeyRoundTrip() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.identities.create(NewIdentity(
        name: "laptop", username: "root", kind: .key,
        secret: keyInput(), passphrase: "phrase"))
    #expect(created.keyType == "ED25519")
    #expect(created.publicKeyFingerprint == "SHA256:abc")
    let credentials = try await fixture.identities.credentials(for: created.id)
    #expect(credentials.privateKey == "private-key-material")
    #expect(credentials.passphrase == "phrase")
    #expect(credentials.password == nil)
    #expect(try await fixture.identities.privateKey(for: created.id) == "private-key-material")
    #expect(try await fixture.identities.passphrase(for: created.id) == "phrase")
}

@Test func identityAgentHoldsNoSecrets() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.identities.create(NewIdentity(name: "agent", username: "dev", kind: .agent))
    let credentials = try await fixture.identities.credentials(for: created.id)
    #expect(credentials.password == nil)
    #expect(credentials.privateKey == nil)
    await #expect(throws: StoreError.secretNotAllowed) {
        try await fixture.identities.create(NewIdentity(
            name: "bad", kind: .agent, secret: SecretInput.password("x")))
    }
}

@Test func identityEnforcesKindRules() async throws {
    let fixture = try StoreFixture()
    await #expect(throws: StoreError.passphraseNotAllowed) {
        try await fixture.identities.create(NewIdentity(
            name: "passphrase", kind: .password,
            secret: SecretInput.password("x"), passphrase: "y"))
    }
    await #expect(throws: StoreError.secretRequired) {
        try await fixture.identities.create(NewIdentity(name: "nokey", kind: .key))
    }
    await #expect(throws: StoreError.secretNotAllowed) {
        try await fixture.identities.create(NewIdentity(
            name: "noinfo", kind: .key, secret: SecretInput.password("key-bytes")))
    }
    await #expect(throws: StoreError.secretNotAllowed) {
        try await fixture.identities.create(NewIdentity(
            name: "mismatch", kind: .password, secret: keyInput()))
    }
}

@Test func identityUpdateRotatesSecrets() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.identities.create(NewIdentity(
        name: "ops", kind: .password, secret: SecretInput.password("old")))
    let updated = try await fixture.identities.update(created.id, IdentityEdit(
        name: "ops", kind: .password, secret: .set(SecretInput.password("new"))))
    #expect(updated.hasSecret)
    #expect(try await fixture.identities.password(for: created.id) == "new")
    #expect(try fixture.secrets.listReferences().count == 1)
}

@Test func identityDeleteRemovesSecrets() async throws {
    let fixture = try StoreFixture()
    let first = try await fixture.identities.create(NewIdentity(
        name: "a", kind: .key, secret: keyInput(), passphrase: "phrase"))
    let second = try await fixture.identities.create(NewIdentity(
        name: "b", kind: .password, secret: SecretInput.password("pw")))
    #expect(try fixture.secrets.listReferences().count == 3)
    try await fixture.identities.delete(first.id)
    #expect(try fixture.secrets.listReferences().count == 1)
    await #expect(throws: StoreError.recordNotFound) { try await fixture.identities.get(first.id) }
    #expect(try await fixture.identities.password(for: second.id) == "pw")
}

@Test func identityCreateRollsBackOnRecordSaveFailure() async throws {
    let fixture = try StoreFixture()
    let fixedID = UUID()
    _ = try await fixture.identities.create(NewIdentity(
        id: fixedID, name: "first", kind: .password, secret: SecretInput.password("pw")))
    await #expect(throws: StoreError.self) {
        try await fixture.identities.create(NewIdentity(
            id: fixedID, name: "second", kind: .password, secret: SecretInput.password("staged")))
    }
    #expect(try await fixture.identities.list().count == 1)
    #expect(try fixture.secrets.listReferences().count == 1)
    #expect(try await fixture.identities.password(for: fixedID) == "pw")
}

@Test func identityCreateFailsWithFailingSecretStore() async throws {
    let container = try makeStoreContainer(inMemory: true)
    let failing = LiveIdentityRepository(container: container, secretStore: FailingSecretStore())
    await #expect(throws: StoreError.secretWriteFailed) {
        try await failing.create(NewIdentity(name: "x", kind: .password, secret: SecretInput.password("pw")))
    }
    #expect(try await failing.list().isEmpty)
}

@Test func identityCredentialsRequireStoredSecrets() async throws {
    let secrets = InMemorySecretStore()
    let fixture = try StoreFixture(secrets: secrets)
    let created = try await fixture.identities.create(NewIdentity(
        name: "ops", kind: .password, secret: SecretInput.password("pw")))
    let refs = try secrets.listReferences()
    #expect(refs.count == 1)
    try secrets.delete(refs.first!)
    await #expect(throws: StoreError.secretMissing) { try await fixture.identities.credentials(for: created.id) }
    await #expect(throws: StoreError.recordNotFound) { try await fixture.identities.credentials(for: UUID()) }
}

@Test func identityReconciliationRemovesOrphans() async throws {
    let fixture = try StoreFixture()
    let kept = try await fixture.identities.create(NewIdentity(
        name: "kept", kind: .password, secret: SecretInput.password("pw")))
    let orphan = UUID()
    try fixture.secrets.save("orphan", ref: orphan)
    #expect(try await fixture.identities.reconcileOrphanSecrets(gracePeriod: 0) == 1)
    #expect(try fixture.secrets.listReferences().count == 1)
    #expect(try await fixture.identities.password(for: kept.id) == "pw")
    #expect(try await fixture.identities.reconcileOrphanSecrets(gracePeriod: 0) == 0)
}

@Test func reconciliationKeepsFreshStagedReferences() async throws {
    let fixture = try StoreFixture()
    let ref = UUID()
    try fixture.secrets.save("staged", ref: ref)
    let context = ModelContext(fixture.container)
    context.insert(SecretLedgerEntry(ref: ref, state: .staged))
    try context.save()
    #expect(try await fixture.identities.reconcileOrphanSecrets(gracePeriod: 3600) == 0)
    #expect(try fixture.secrets.load(ref) == "staged")
    #expect(try await fixture.identities.reconcileOrphanSecrets(gracePeriod: 0) == 1)
    #expect(try fixture.secrets.load(ref) == nil)
}

@Test func reconciliationRemovesAgedStagedReferences() async throws {
    let fixture = try StoreFixture()
    let ref = UUID()
    try fixture.secrets.save("staged", ref: ref)
    let context = ModelContext(fixture.container)
    context.insert(SecretLedgerEntry(
        ref: ref, state: .staged, createdAt: Date().addingTimeInterval(-7200)))
    try context.save()
    #expect(try await fixture.identities.reconcileOrphanSecrets(gracePeriod: 3600) == 1)
    #expect(try fixture.secrets.load(ref) == nil)
}

@Test func reconciliationKeepsReferencedRows() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.identities.create(NewIdentity(
        name: "kept", kind: .password, secret: SecretInput.password("pw")))
    let context = ModelContext(fixture.container)
    let identities = try context.fetch(FetchDescriptor<Identity>())
    let record = try #require(identities.first(where: { $0.id == created.id }))
    let ref = try #require(record.secret?.ref)
    context.insert(SecretLedgerEntry(
        ref: ref, state: .retired, createdAt: Date().addingTimeInterval(-7200)))
    try context.save()
    #expect(try await fixture.identities.reconcileOrphanSecrets(gracePeriod: 0) == 0)
    #expect(try await fixture.identities.password(for: created.id) == "pw")
}

@Test func identityKeyToPasswordRequiresFreshSecret() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.identities.create(NewIdentity(
        name: "laptop", username: "root", kind: .key, secret: keyInput()))
    let before = try await fixture.secrets.listReferences()
    await #expect(throws: StoreError.secretChangeRequired) {
        try await fixture.identities.update(created.id, IdentityEdit(
            name: "laptop", username: "root", kind: .password))
    }
    let converted = try await fixture.identities.update(created.id, IdentityEdit(
        name: "laptop", username: "root", kind: .password,
        secret: .set(.password("fresh"))))
    #expect(converted.kind == .password)
    #expect(converted.publicKeyFingerprint == nil)
    #expect(try await fixture.identities.password(for: created.id) == "fresh")
    #expect(try await fixture.identities.privateKey(for: created.id) == nil)
    let after = try await fixture.secrets.listReferences()
    #expect(after.count == 1)
    #expect(after.isDisjoint(with: before))
}

@Test func identityPasswordToKeyRequiresFreshSecret() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.identities.create(NewIdentity(
        name: "ops", username: "deploy", kind: .password, secret: .password("pw")))
    await #expect(throws: StoreError.secretChangeRequired) {
        try await fixture.identities.update(created.id, IdentityEdit(
            name: "ops", username: "deploy", kind: .key))
    }
    let converted = try await fixture.identities.update(created.id, IdentityEdit(
        name: "ops", username: "deploy", kind: .key, secret: .set(keyInput())))
    #expect(converted.kind == .key)
    #expect(converted.publicKeyFingerprint == "SHA256:abc")
    #expect(try await fixture.identities.privateKey(for: created.id) == "private-key-material")
    #expect(try await fixture.identities.password(for: created.id) == nil)
}

@Test func identityKeyRotationRequiresPassphraseDecision() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.identities.create(NewIdentity(
        name: "laptop", username: "root", kind: .key,
        secret: keyInput(), passphrase: "old"))
    await #expect(throws: StoreError.passphraseChangeRequired) {
        try await fixture.identities.update(created.id, IdentityEdit(
            name: "laptop", username: "root", kind: .key, secret: .set(keyInput())))
    }
    let rotated = try await fixture.identities.update(created.id, IdentityEdit(
        name: "laptop", username: "root", kind: .key,
        secret: .set(keyInput()), passphrase: .remove))
    #expect(!rotated.hasPassphrase)
    #expect(try await fixture.identities.passphrase(for: created.id) == nil)
    let rotatedAgain = try await fixture.identities.update(created.id, IdentityEdit(
        name: "laptop", username: "root", kind: .key,
        secret: .set(keyInput()), passphrase: .set("new")))
    #expect(rotatedAgain.hasPassphrase)
    #expect(try await fixture.identities.passphrase(for: created.id) == "new")
}

@Test func identityCreateCleansUpAfterSecondWriteFailure() async throws {
    let secrets = FailSecondWriteSecretStore()
    let fixture = try StoreFixture(secrets: secrets)
    await #expect(throws: StoreError.secretWriteFailed) {
        try await fixture.identities.create(NewIdentity(
            name: "x", kind: .key, secret: keyInput(), passphrase: "phrase"))
    }
    #expect(try await fixture.identities.list().isEmpty)
    #expect(try secrets.listReferences().isEmpty)
}

@Test func identityUpdateReportsFailedRetiredDelete() async throws {
    let secrets = DeleteFailingSecretStore()
    let fixture = try StoreFixture(secrets: secrets)
    let created = try await fixture.identities.create(NewIdentity(
        name: "ops", kind: .password, secret: .password("old")))
    await #expect(throws: StoreError.secretDeleteFailed) {
        try await fixture.identities.update(created.id, IdentityEdit(
            name: "ops", kind: .password, secret: .set(.password("new"))))
    }
    #expect(try await fixture.identities.password(for: created.id) == "new")
    #expect(try secrets.listReferences().count == 2)
}

@Test func identityDeleteReportsFailedCleanup() async throws {
    let secrets = DeleteFailingSecretStore()
    let fixture = try StoreFixture(secrets: secrets)
    let created = try await fixture.identities.create(NewIdentity(
        name: "ops", kind: .password, secret: .password("pw")))
    await #expect(throws: StoreError.secretDeleteFailed) {
        try await fixture.identities.delete(created.id)
    }
    #expect(try await fixture.identities.list().isEmpty)
    #expect(try secrets.listReferences().count == 1)
}

@Test func credentialDescriptionsRedactSecrets() {
    let password = SecretInput.password("s3cret-pw")
    #expect(!"\(password)".contains("s3cret-pw"))
    #expect(!String(reflecting: password).contains("s3cret-pw"))
    let key = SecretInput.privateKey(text: "key-bytes-9", keyInfo: ImportedKey(
        isEncrypted: false, keyType: "ED25519", fingerprint: "SHA256:abc"))
    #expect(!"\(key)".contains("key-bytes-9"))
    #expect(!String(reflecting: key).contains("key-bytes-9"))
    #expect("\(key)".contains("ED25519"))
    #expect(!"\(SecretChange.set(password))".contains("s3cret-pw"))
    #expect(!String(reflecting: PassphraseChange.set("phrase-9")).contains("phrase-9"))
    let draft = NewIdentity(
        name: "ops", username: "deploy", kind: .password,
        secret: password, passphrase: "phrase-9")
    #expect(!"\(draft)".contains("s3cret-pw"))
    #expect(!"\(draft)".contains("phrase-9"))
    #expect(!String(reflecting: draft).contains("s3cret-pw"))
    #expect("\(draft)".contains("ops"))
    let edit = IdentityEdit(
        name: "ops", kind: .password, secret: .set(password),
        passphrase: .set("phrase-9"))
    #expect(!"\(edit)".contains("s3cret-pw"))
    #expect(!String(reflecting: edit).contains("phrase-9"))
    let credentials = IdentityCredentials(
        username: "deploy", password: "s3cret-pw", privateKey: "key-bytes-9", passphrase: "phrase-9")
    for rendered in ["\(credentials)", String(reflecting: credentials)] {
        #expect(!rendered.contains("s3cret-pw"))
        #expect(!rendered.contains("key-bytes-9"))
        #expect(!rendered.contains("phrase-9"))
        #expect(rendered.contains("deploy"))
    }
    let connection = HostConnectionSecrets(
        host: HostSnapshot(
            id: UUID(), label: "web", hostname: "example.com", port: 22,
            folderID: nil, folderName: nil, identityID: nil, identityName: nil,
            usernameOverride: "", jumpHostID: nil, jumpHostLabel: nil,
            tint: nil, paletteID: nil, fontFamily: nil, fontSize: nil,
            startupCommand: "", aiVisible: false, detectedOS: "",
            sortIndex: 0, createdAt: Date(), lastConnectedAt: nil),
        username: "deploy", password: "s3cret-pw", privateKey: "key-bytes-9", passphrase: "phrase-9")
    for rendered in ["\(connection)", String(reflecting: connection)] {
        #expect(!rendered.contains("s3cret-pw"))
        #expect(!rendered.contains("key-bytes-9"))
        #expect(!rendered.contains("phrase-9"))
    }
}

@Test func identityCredentialsRequireStoredPassphrase() async throws {
    let secrets = DropSecondSaveSecretStore()
    let fixture = try StoreFixture(secrets: secrets)
    let created = try await fixture.identities.create(NewIdentity(
        name: "laptop", username: "root", kind: .key,
        secret: keyInput(), passphrase: "phrase"))
    #expect(try await fixture.identities.privateKey(for: created.id) == "private-key-material")
    await #expect(throws: StoreError.secretMissing) {
        try await fixture.identities.passphrase(for: created.id)
    }
    await #expect(throws: StoreError.secretMissing) {
        try await fixture.identities.credentials(for: created.id)
    }
}

@Test func passwordIdentityWithoutSecretAsksEveryTime() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.identities.create(NewIdentity(
        name: "ask", username: "dev", kind: .password))
    #expect(!created.hasSecret)
    let credentials = try await fixture.identities.credentials(for: created.id)
    #expect(credentials.username == "dev")
    #expect(credentials.password == nil)
    #expect(try await fixture.identities.password(for: created.id) == nil)
    await #expect(throws: StoreError.passphraseNotAllowed) {
        try await fixture.identities.create(NewIdentity(name: "bad", kind: .password, passphrase: "x"))
    }
}

@Test func passwordIdentityCanDropItsSavedSecret() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.identities.create(NewIdentity(
        name: "ops", kind: .password, secret: SecretInput.password("old")))
    let updated = try await fixture.identities.update(created.id, IdentityEdit(
        name: "ops", kind: .password, secret: .remove))
    #expect(!updated.hasSecret)
    #expect(try await fixture.identities.credentials(for: created.id).password == nil)
    let kept = try await fixture.identities.update(created.id, IdentityEdit(name: "ops2", kind: .password))
    #expect(!kept.hasSecret)
}
