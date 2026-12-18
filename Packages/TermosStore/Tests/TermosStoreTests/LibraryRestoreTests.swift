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
    let identity = Identity(
        name: "Original", username: "user", kind: .password, secret: .password(originalRef)
    )
    let context = ModelContext(container)
    context.insert(identity)
    try context.save()
    try secrets.backing.save("original", ref: originalRef)
    let repository = LiveLibraryArchiveRepository(container: container) { pending in
        #expect(pending.hasChanges)
        #expect(try pending.fetch(FetchDescriptor<Folder>()).count == 1)
        #expect(try secrets.listReferences().count == 3)
        throw StoreError.saveFailed
    }
    let incomingID = UUID()
    let archive = LibraryArchive(
        folders: [FolderSnapshot(id: UUID(), name: "Incoming", symbol: "folder", kind: .hosts, sortIndex: 4, createdAt: .now)],
        identities: [
            IdentitySnapshot(
                id: identity.id, name: "Replacement", username: "user", kind: .password, hasSecret: true,
                hasPassphrase: false, publicKeyFingerprint: nil, keyType: nil, sortIndex: 2, createdAt: .now
            ),
            IdentitySnapshot(
                id: incomingID, name: "New", username: "user", kind: .password, hasSecret: true,
                hasPassphrase: false, publicKeyFingerprint: nil, keyType: nil, sortIndex: 3, createdAt: .now
            ),
        ]
    )
    let before = try repository.snapshot()
    let expected: LibraryRestoreError = secretFailure ? .secretStore : .store
    #expect(throws: expected) {
        try repository.restore(archive, credentials: [
            identity.id: IdentityCredentials(username: "user", password: "replacement", privateKey: nil, passphrase: nil),
            incomingID: IdentityCredentials(username: "user", password: "new", privateKey: nil, passphrase: nil),
        ], in: secrets)
    }
    #expect(try repository.snapshot() == before)
    #expect(try secrets.listReferences() == [originalRef])
    #expect(try secrets.load(originalRef) == "original")
    #expect(try context.fetch(FetchDescriptor<SecretLedgerEntry>()).isEmpty)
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
