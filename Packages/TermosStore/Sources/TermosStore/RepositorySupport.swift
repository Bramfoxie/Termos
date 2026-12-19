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
    static func section(in context: ModelContext, id: UUID) throws -> FolderSection {
        let sections = try context.fetch(FetchDescriptor<FolderSection>())
        guard let section = sections.first(where: { $0.id == id }) else {
            throw StoreError.recordNotFound
        }
        return section
    }

    /// The section `id` of `folder` for a host. Nil for no section; a section of another folder,
    /// or any section without a folder, is refused.
    @StoreActor
    static func sectionChecked(in context: ModelContext, id: UUID?, folder: Folder?) throws -> FolderSection? {
        guard let id else { return nil }
        guard let folder, let section = folder.sections.first(where: { $0.id == id }) else {
            throw StoreError.unknownSection
        }
        return section
    }

    @StoreActor
    static func key(in context: ModelContext, id: UUID) throws -> Identity {
        let keys = try context.fetch(FetchDescriptor<Identity>())
        guard let key = keys.first(where: { $0.id == id && $0.kind == .key }) else {
            throw StoreError.recordNotFound
        }
        return key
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

    /// The private key and passphrase of `key`. Throws `secretMissing` when a referenced item is gone.
    static func keySecrets(for key: Identity, store: any SecretStore) throws -> KeySecrets? {
        guard case .privateKey(let ref) = key.secret else { return nil }
        guard let privateKey = try store.load(ref) else { throw StoreError.secretMissing }
        var passphrase: String?
        if let passphraseRef = key.passphraseRef {
            guard let loaded = try store.load(passphraseRef) else { throw StoreError.secretMissing }
            passphrase = loaded
        }
        return KeySecrets(privateKey: privateKey, passphrase: passphrase)
    }

    /// Writes `value` under a new reference recorded as staged in the ledger, so a crash before
    /// the record that refers to it is saved leaves an item that orphan reconciliation removes.
    /// The caller removes the ledger row in the save that stores the reference.
    @StoreActor
    static func stageSecret(_ value: String, store: any SecretStore, in context: ModelContext) throws -> UUID {
        let ref = UUID()
        insertLedger([ref], state: .staged, in: context)
        try save(context)
        do {
            try store.save(value, ref: ref)
        } catch {
            discardStaged([ref], store: store, in: context)
            if let error = error as? StoreError { throw error }
            throw StoreError.secretWriteFailed
        }
        return ref
    }

    @StoreActor
    static func discardStaged(_ refs: [UUID], store: any SecretStore, in context: ModelContext) {
        for ref in refs { try? store.delete(ref) }
        try? removeLedger(refs, in: context)
        try? save(context)
    }

    /// Deletes Keychain items whose records were saved as retired, then their ledger rows. A failed
    /// delete leaves the row, and orphan reconciliation tries again.
    @StoreActor
    static func deleteRetired(_ refs: [UUID], store: any SecretStore, in context: ModelContext) throws {
        guard !refs.isEmpty else { return }
        do {
            for ref in refs { try store.delete(ref) }
        } catch {
            if let error = error as? StoreError { throw error }
            throw StoreError.secretDeleteFailed
        }
        try removeLedger(refs, in: context)
        try save(context)
    }

    /// Every Keychain reference a record holds: keys and passphrases, identities not yet migrated,
    /// host passwords and saved passwords.
    @StoreActor
    static func referencedSecrets(in context: ModelContext) throws -> Set<UUID> {
        var refs = Set<UUID>()
        for identity in try context.fetch(FetchDescriptor<Identity>()) {
            if let secret = identity.secret { refs.insert(secret.ref) }
            if let ref = identity.passphraseRef { refs.insert(ref) }
        }
        for host in try context.fetch(FetchDescriptor<Host>()) {
            if let ref = host.passwordRef { refs.insert(ref) }
        }
        for saved in try context.fetch(FetchDescriptor<SavedPassword>()) {
            if let ref = saved.secretRef { refs.insert(ref) }
        }
        return refs
    }
}
