import Foundation
import SwiftData
import Testing

@testable import TermosStore

@Test func keyRoundTrip() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.keys.create(NewKey(name: "laptop", privateKey: testKey(), passphrase: "phrase"))
    #expect(created.keyType == "ED25519")
    #expect(created.publicKeyFingerprint == "SHA256:abc")
    #expect(created.hasPrivateKey)
    #expect(created.hasPassphrase)
    let secrets = try #require(try await fixture.keys.secrets(for: created.id))
    #expect(secrets.privateKey == testKey().text)
    #expect(secrets.passphrase == "phrase")
    #expect(try await fixture.keys.privateKey(for: created.id) == testKey().text)
    #expect(try await fixture.keys.passphrase(for: created.id) == "phrase")
}

@Test func keyUpdateRotatesSecretsAndNeedsAPassphraseDecision() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.keys.create(NewKey(name: "laptop", privateKey: testKey(), passphrase: "old"))
    await #expect(throws: StoreError.passphraseChangeRequired) {
        try await fixture.keys.update(created.id, KeyEdit(name: "laptop", privateKey: testKey("new", fingerprint: "SHA256:new")))
    }
    let rotated = try await fixture.keys.update(
        created.id, KeyEdit(name: "laptop", privateKey: testKey("new", fingerprint: "SHA256:new"), passphrase: .remove))
    #expect(!rotated.hasPassphrase)
    #expect(rotated.publicKeyFingerprint == "SHA256:new")
    #expect(try await fixture.keys.privateKey(for: created.id) == "new")
    #expect(try fixture.secrets.listReferences().count == 1)
    let renamed = try await fixture.keys.update(created.id, KeyEdit(name: "work", passphrase: .set("p2")))
    #expect(renamed.name == "work")
    #expect(try await fixture.keys.passphrase(for: created.id) == "p2")
    #expect(try fixture.secrets.listReferences().count == 2)
}

@Test func deletingAKeyRemovesItsSecretsAndSetsItsHostsToAsk() async throws {
    let fixture = try StoreFixture()
    let key = try await fixture.keys.create(NewKey(name: "a", privateKey: testKey(), passphrase: "phrase"))
    let host = try await fixture.hosts.create(NewHost(
        label: "web", hostname: "example.com", username: "deploy", authMethod: .key, keyID: key.id))
    #expect(try fixture.secrets.listReferences().count == 2)
    try await fixture.keys.delete(key.id)
    #expect(try fixture.secrets.listReferences().isEmpty)
    await #expect(throws: StoreError.recordNotFound) { try await fixture.keys.get(key.id) }
    let after = try await fixture.hosts.get(host.id)
    #expect(after.authMethod == .ask)
    #expect(after.keyID == nil)
    #expect(after.username == "deploy")
}

@Test func keyCreateCleansUpAfterAFailedWrite() async throws {
    let secrets = FailSecondWriteSecretStore()
    let fixture = try StoreFixture(secrets: secrets)
    await #expect(throws: StoreError.secretWriteFailed) {
        try await fixture.keys.create(NewKey(name: "x", privateKey: testKey(), passphrase: "phrase"))
    }
    #expect(try await fixture.keys.list().isEmpty)
    #expect(try secrets.listReferences().isEmpty)
    let failing = LiveKeyRepository(container: try makeStoreContainer(inMemory: true), secretStore: FailingSecretStore())
    await #expect(throws: StoreError.secretWriteFailed) {
        try await failing.create(NewKey(name: "x", privateKey: testKey()))
    }
}

@Test func keySecretsRequireStoredItems() async throws {
    let secrets = DropSecondSaveSecretStore()
    let fixture = try StoreFixture(secrets: secrets)
    let created = try await fixture.keys.create(NewKey(name: "laptop", privateKey: testKey(), passphrase: "phrase"))
    #expect(try await fixture.keys.privateKey(for: created.id) == testKey().text)
    await #expect(throws: StoreError.secretMissing) { try await fixture.keys.passphrase(for: created.id) }
    await #expect(throws: StoreError.secretMissing) { try await fixture.keys.secrets(for: created.id) }
}

@Test func keyDeleteReportsAFailedCleanup() async throws {
    let secrets = DeleteFailingSecretStore()
    let fixture = try StoreFixture(secrets: secrets)
    let created = try await fixture.keys.create(NewKey(name: "a", privateKey: testKey()))
    await #expect(throws: StoreError.secretDeleteFailed) { try await fixture.keys.delete(created.id) }
    #expect(try await fixture.keys.list().isEmpty)
    #expect(try secrets.listReferences().count == 1)
}

@Test func reconciliationRemovesOrphansAndKeepsEveryOwnedSecret() async throws {
    let fixture = try StoreFixture()
    let key = try await fixture.keys.create(NewKey(name: "kept", privateKey: testKey(), passphrase: "p"))
    let host = try await fixture.hosts.create(NewHost(
        label: "db", hostname: "db.example.com", authMethod: .password, password: "pw"))
    let context = ModelContext(fixture.container)
    let savedRef = UUID()
    try fixture.secrets.save("unused", ref: savedRef)
    context.insert(SavedPassword(name: "old", username: "root", secretRef: savedRef))
    try context.save()
    try fixture.secrets.save("orphan", ref: UUID())
    #expect(try await fixture.keys.reconcileOrphanSecrets(gracePeriod: -1) == 1)
    #expect(try fixture.secrets.listReferences().count == 4)
    #expect(try await fixture.keys.passphrase(for: key.id) == "p")
    #expect(try await fixture.hosts.password(for: host.id) == "pw")
    #expect(try await fixture.keys.reconcileOrphanSecrets(gracePeriod: -1) == 0)
}

@Test func reconciliationKeepsFreshStagedReferences() async throws {
    let fixture = try StoreFixture()
    let ref = UUID()
    try fixture.secrets.save("staged", ref: ref)
    let context = ModelContext(fixture.container)
    context.insert(SecretLedgerEntry(ref: ref, state: .staged))
    try context.save()
    #expect(try await fixture.keys.reconcileOrphanSecrets(gracePeriod: 3600) == 0)
    #expect(try fixture.secrets.load(ref) == "staged")
    #expect(try await fixture.keys.reconcileOrphanSecrets(gracePeriod: -1) == 1)
    #expect(try fixture.secrets.load(ref) == nil)
}

@Test func reconciliationKeepsReferencedRows() async throws {
    let fixture = try StoreFixture()
    let host = try await fixture.hosts.create(NewHost(
        label: "db", hostname: "db.example.com", authMethod: .password, password: "pw"))
    let context = ModelContext(fixture.container)
    let record = try #require(try context.fetch(FetchDescriptor<TermosStore.Host>()).first)
    let ref = try #require(record.passwordRef)
    context.insert(SecretLedgerEntry(ref: ref, state: .retired, createdAt: Date().addingTimeInterval(-7200)))
    try context.save()
    #expect(try await fixture.keys.reconcileOrphanSecrets(gracePeriod: 0) == 0)
    #expect(try await fixture.hosts.password(for: host.id) == "pw")
}

@Test func savedPasswordsCanBeReadAndDeleted() async throws {
    let fixture = try StoreFixture()
    let ref = UUID()
    try fixture.secrets.save("kept", ref: ref)
    let context = ModelContext(fixture.container)
    let entry = SavedPassword(name: "old admin", username: "admin", secretRef: ref)
    context.insert(entry)
    try context.save()
    let list = try await fixture.savedPasswords.list()
    #expect(list.map(\.name) == ["old admin"])
    #expect(list.first?.hasSecret == true)
    #expect(try await fixture.savedPasswords.password(for: entry.id) == "kept")
    try await fixture.savedPasswords.delete(entry.id)
    #expect(try await fixture.savedPasswords.list().isEmpty)
    #expect(try fixture.secrets.listReferences().isEmpty)
}

@Test func credentialDescriptionsRedactSecrets() {
    let key = testKey("key-bytes-9")
    #expect(!"\(key)".contains("key-bytes-9"))
    #expect(!String(reflecting: key).contains("key-bytes-9"))
    #expect("\(key)".contains("ED25519"))
    #expect(!String(reflecting: PassphraseChange.set("phrase-9")).contains("phrase-9"))
    let draft = NewKey(name: "ops", privateKey: key, passphrase: "phrase-9")
    #expect(!"\(draft)".contains("key-bytes-9"))
    #expect(!"\(draft)".contains("phrase-9"))
    #expect("\(draft)".contains("ops"))
    let edit = KeyEdit(name: "ops", privateKey: key, passphrase: .set("phrase-9"))
    #expect(!"\(edit)".contains("key-bytes-9"))
    #expect(!String(reflecting: edit).contains("phrase-9"))
    let secrets = KeySecrets(privateKey: "key-bytes-9", passphrase: "phrase-9")
    for rendered in ["\(secrets)", String(reflecting: secrets)] {
        #expect(!rendered.contains("key-bytes-9"))
        #expect(!rendered.contains("phrase-9"))
    }
    #expect(!"\(HostPasswordChange.set("s3cret-pw"))".contains("s3cret-pw"))
    var hostEdit = HostEdit(label: "web", hostname: "example.com")
    hostEdit.password = .set("s3cret-pw")
    #expect(!String(reflecting: HostPasswordChange.set("s3cret-pw")).contains("s3cret-pw"))
    let archive = ArchiveSecrets(hostPasswords: [UUID(): "s3cret-pw"], keys: [UUID(): secrets])
    #expect(!"\(archive)".contains("s3cret-pw"))
    let connection = HostConnectionSecrets(
        host: HostSnapshot(
            id: UUID(), label: "web", hostname: "example.com", port: 22,
            folderID: nil, folderName: nil, jumpHostID: nil, jumpHostLabel: nil,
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
