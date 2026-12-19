import Foundation
import SwiftData
import Testing
@testable import TermosStore

@StoreActor
@Test(arguments: [false, true])
func libraryRestoreRollsBackOnStoreOrCredentialFailure(secretFailure: Bool) throws {
    let container = try makeStoreContainer(inMemory: true)
    let secrets = FailingRestoreSecrets(failWrite: secretFailure)
    let originalRef = UUID()
    let host = TermosStore.Host(label: "Original", hostname: "a.example.com", username: "user", authMethod: .password, passwordRef: originalRef)
    let context = ModelContext(container)
    context.insert(host)
    try context.save()
    try secrets.backing.save("original", ref: originalRef)
    let repository = LiveLibraryArchiveRepository(container: container) { pending in
        #expect(pending.hasChanges)
        #expect(try pending.fetch(FetchDescriptor<Folder>()).count == 1)
        #expect(try secrets.listReferences().count == 3)
        throw StoreError.saveFailed
    }
    let incomingID = UUID()
    func record(_ id: UUID, _ label: String) -> HostSnapshot {
        HostSnapshot(
            id: id, label: label, hostname: "a.example.com", port: 22, folderID: nil, folderName: nil,
            username: "user", authMethod: .password, hasPassword: true, jumpHostID: nil, jumpHostLabel: nil,
            tint: nil, paletteID: nil, fontFamily: nil, fontSize: nil, startupCommand: "", aiVisible: false,
            detectedOS: "", sortIndex: 2, createdAt: .now, lastConnectedAt: nil)
    }
    let archive = LibraryArchive(
        folders: [FolderSnapshot(id: UUID(), name: "Incoming", symbol: "folder", kind: .hosts, sortIndex: 4, createdAt: .now)],
        hosts: [record(host.id, "Replacement"), record(incomingID, "New")]
    )
    let before = try repository.snapshot()
    let expected: LibraryRestoreError = secretFailure ? .secretStore : .store
    #expect(throws: expected) {
        try repository.restore(
            archive, secrets: ArchiveSecrets(hostPasswords: [host.id: "replacement", incomingID: "new"]), in: secrets)
    }
    #expect(try repository.snapshot() == before)
    #expect(try secrets.listReferences() == [originalRef])
    #expect(try secrets.load(originalRef) == "original")
    #expect(try context.fetch(FetchDescriptor<SecretLedgerEntry>()).isEmpty)
}

@StoreActor
@Test func libraryRestoreWritesHostPasswordsKeysAndSavedPasswords() throws {
    let source = try StoreFixture()
    let secrets = InMemorySecretStore()
    let target = try StoreFixture(secrets: secrets)
    let sourceRepository = LiveLibraryArchiveRepository(container: source.container)
    let key = try LiveKeyRepository(container: source.container, secretStore: source.secrets)
        .create(NewKey(name: "laptop", privateKey: testKey(), passphrase: "phrase"))
    let keyed = try LiveHostRepository(container: source.container, secretStore: source.secrets).create(NewHost(
        label: "api", hostname: "api.example.com", username: "deploy", authMethod: .key, keyID: key.id))
    let passworded = try LiveHostRepository(container: source.container, secretStore: source.secrets).create(NewHost(
        label: "db", hostname: "db.example.com", username: "admin", authMethod: .password, password: "pw"))
    let savedRef = UUID()
    try source.secrets.save("old", ref: savedRef)
    let context = ModelContext(source.container)
    let saved = SavedPassword(name: "spare", username: "spare", secretRef: savedRef)
    context.insert(saved)
    try context.save()

    let archive = try sourceRepository.snapshot()
    let archiveSecrets = try sourceRepository.secrets(of: archive, in: source.secrets)
    #expect(archiveSecrets.hostPasswords == [passworded.id: "pw"])
    #expect(archiveSecrets.keys[key.id] == KeySecrets(privateKey: testKey().text, passphrase: "phrase"))
    #expect(archiveSecrets.savedPasswords == [saved.id: "old"])

    try LiveLibraryArchiveRepository(container: target.container).restore(archive, secrets: archiveSecrets, in: secrets)
    let hosts = LiveHostRepository(container: target.container, secretStore: secrets)
    #expect(try hosts.password(for: passworded.id) == "pw")
    #expect(try hosts.get(keyed.id).keyID == key.id)
    #expect(try hosts.connectionSecrets(for: keyed.id).passphrase == "phrase")
    #expect(try LiveSavedPasswordRepository(container: target.container, secretStore: secrets).password(for: saved.id) == "old")
    #expect(try secrets.listReferences().count == 4)
}

private final class FailingRestoreSecrets: SecretStore {
    let backing = InMemorySecretStore()
    let failWrite: Bool

    init(failWrite: Bool) {
        self.failWrite = failWrite
    }

    func save(_ secret: String, ref: UUID) throws -> UUID {
        let result = try backing.save(secret, ref: ref)
        if failWrite, try backing.listReferences().count == 3 { throw StoreError.secretWriteFailed }
        return result
    }

    func load(_ ref: UUID) throws -> String? { try backing.load(ref) }
    func delete(_ ref: UUID) throws { try backing.delete(ref) }
    func listReferences() throws -> Set<UUID> { try backing.listReferences() }
    func creationDate(of ref: UUID) throws -> Date? { try backing.creationDate(of: ref) }
}
