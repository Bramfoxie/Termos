import Foundation
import SwiftData

enum StoreSupport {
    @StoreActor
    static func save(_ context: ModelContext) throws {
        do {
            try context.save()
        } catch {
            throw StoreError.saveFailed
        }
    }

    @StoreActor
    static func folder(in context: ModelContext, id: UUID) throws -> Folder {
        let folders = try context.fetch(FetchDescriptor<Folder>())
        guard let folder = folders.first(where: { $0.id == id }) else {
            throw StoreError.recordNotFound
        }
        return folder
    }

    @StoreActor
    static func identity(in context: ModelContext, id: UUID) throws -> Identity {
        let identities = try context.fetch(FetchDescriptor<Identity>())
        guard let identity = identities.first(where: { $0.id == id }) else {
            throw StoreError.recordNotFound
        }
        return identity
    }

    @StoreActor
    static func host(in context: ModelContext, id: UUID) throws -> Host {
        let hosts = try context.fetch(FetchDescriptor<Host>())
        guard let host = hosts.first(where: { $0.id == id }) else {
            throw StoreError.recordNotFound
        }
        return host
    }

    @StoreActor
    static func forward(in context: ModelContext, id: UUID) throws -> Forward {
        let forwards = try context.fetch(FetchDescriptor<Forward>())
        guard let forward = forwards.first(where: { $0.id == id }) else {
            throw StoreError.recordNotFound
        }
        return forward
    }

    @StoreActor
    static func folderChecked(in context: ModelContext, id: UUID?, kind: FolderKind) throws -> Folder? {
        guard let id else { return nil }
        let folders = try context.fetch(FetchDescriptor<Folder>())
        guard let folder = folders.first(where: { $0.id == id }) else {
            throw StoreError.unknownFolder
        }
        guard folder.kind == kind else { throw StoreError.folderKindMismatch }
        return folder
    }

    @StoreActor
    static func nextSortIndex(_ values: [Int]) -> Int {
        (values.max() ?? -1) + 1
    }

    @StoreActor
    static func insertLedger(_ refs: [UUID], state: SecretLedgerState, in context: ModelContext) {
        for ref in refs {
            context.insert(SecretLedgerEntry(ref: ref, state: state))
        }
    }

    @StoreActor
    static func removeLedger(_ refs: [UUID], in context: ModelContext) throws {
        let rows = try context.fetch(FetchDescriptor<SecretLedgerEntry>())
        for row in rows where refs.contains(row.ref) {
            context.delete(row)
        }
    }

    @StoreActor
    static func ledgerEntries(in context: ModelContext) throws -> [SecretLedgerEntry] {
        try context.fetch(FetchDescriptor<SecretLedgerEntry>())
    }

    @StoreActor
    static func reorder<T>(
        _ items: [T],
        ids: [UUID],
        idOf: (T) -> UUID,
        setIndex: (T, Int) -> Void
    ) throws {
        guard Set(ids).count == ids.count,
              Set(ids) == Set(items.map(idOf)) else {
            throw StoreError.reorderMismatch
        }
        let byID = Dictionary(uniqueKeysWithValues: items.map { (idOf($0), $0) })
        for (index, id) in ids.enumerated() {
            setIndex(byID[id]!, index)
        }
    }

    static func credentials(for identity: Identity, store: any SecretStore) throws -> IdentityCredentials {
        switch identity.secret {
        case .password(let ref):
            guard let password = try store.load(ref) else {
                throw StoreError.secretMissing
            }
            return IdentityCredentials(username: identity.username, password: password, privateKey: nil, passphrase: nil)
        case .privateKey(let ref):
            guard let privateKey = try store.load(ref) else {
                throw StoreError.secretMissing
            }
            let passphrase: String?
            if let passphraseRef = identity.passphraseRef {
                guard let loaded = try store.load(passphraseRef) else {
                    throw StoreError.secretMissing
                }
                passphrase = loaded
            } else {
                passphrase = nil
            }
            return IdentityCredentials(
                username: identity.username,
                password: nil,
                privateKey: privateKey,
                passphrase: passphrase
            )
        case nil:
            guard identity.kind == .agent || identity.kind == .password else {
                throw StoreError.secretMissing
            }
            return IdentityCredentials(username: identity.username, password: nil, privateKey: nil, passphrase: nil)
        }
    }
}
