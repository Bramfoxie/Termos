import Foundation
import SwiftData

/// Moves the login of every host from its schema version 3 identity to the host: the user name,
/// the method and, for a password identity, a copy of the password in a Keychain item of the host.
///
/// Every step leaves a state the next run continues from:
/// 1. A password identity that no host uses becomes a `SavedPassword` with the same Keychain item,
///    in one save.
/// 2. Each host not yet migrated gets its user name and method. A password is read once per
///    identity, written under a new reference staged in the ledger, read back and compared, and
///    only then stored on the host. A denied read leaves the host as it is.
/// 3. A password or agent identity whose hosts are all migrated is deleted with its Keychain items,
///    recorded as retired in the ledger first, so orphan reconciliation finishes an interrupted
///    delete.
///
/// It must run only on the Keychain the store's references belong to: an empty in-memory store
/// would make every password read as missing.
public struct CredentialMigration: Sendable {
    public struct Report: Sendable, Equatable {
        public var migratedHosts = 0
        /// Password identities without hosts kept as saved passwords.
        public var keptPasswords = 0
        public var removedIdentities = 0
        /// Hosts whose password read was not allowed. They are tried again on the next run.
        public var denied = 0
        /// Hosts or items left for another reason.
        public var failed = 0

        public var isComplete: Bool { denied == 0 && failed == 0 }
    }

    /// Points between the writes of one step, where tests stop a run as a crash would.
    enum Checkpoint: Sendable, CaseIterable {
        case afterSavedPasswords
        case afterStage
        case afterWrite
        case afterVerify
        case afterHostSave
        case afterRetireSave
        case afterDelete
    }

    /// Thrown by a test checkpoint to end a run at once.
    struct Interrupted: Error {}

    private let container: ModelContainer
    private let secrets: any SecretStore
    private let checkpoint: @Sendable (Checkpoint) throws -> Void

    public init(container: ModelContainer, secretStore: any SecretStore) {
        self.init(container: container, secretStore: secretStore, checkpoint: { _ in })
    }

    init(container: ModelContainer, secretStore: any SecretStore, checkpoint: @escaping @Sendable (Checkpoint) throws -> Void) {
        self.container = container
        self.secrets = secretStore
        self.checkpoint = checkpoint
    }

    /// True while a host or an identity of schema version 3 is left. Reads the store only.
    @StoreActor
    public func isNeeded() throws -> Bool {
        let context = ModelContext(container)
        if try context.fetch(FetchDescriptor<Host>()).contains(where: { !$0.isCredentialMigrated }) { return true }
        return try context.fetch(FetchDescriptor<Identity>()).contains { $0.kind != .key }
    }

    /// Blocks while the system asks the user to allow access to a Keychain item.
    @StoreActor
    public func run() throws -> Report {
        let context = ModelContext(container)
        var report = Report()
        try keepUnusedPasswords(in: context, report: &report)
        try checkpoint(.afterSavedPasswords)
        var passwords: [UUID: String?] = [:]
        let hosts = try context.fetch(FetchDescriptor<Host>())
            .filter { !$0.isCredentialMigrated }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        for host in hosts {
            do {
                try Self.migrate(host, missingIsError: false, passwords: &passwords, store: secrets, in: context, checkpoint: checkpoint)
                report.migratedHosts += 1
            } catch let interrupted as Interrupted {
                throw interrupted
            } catch StoreError.secretAccessDenied {
                context.rollback()
                report.denied += 1
            } catch {
                context.rollback()
                report.failed += 1
            }
        }
        try retireIdentities(in: context, report: &report)
        return report
    }

    /// Migrates one host before an edit is applied to it. A missing or unreadable password throws,
    /// so an edit never drops a password the migration at launch could still copy.
    @StoreActor
    static func migrateForEdit(_ host: Host, store: any SecretStore, in context: ModelContext) throws {
        var passwords: [UUID: String?] = [:]
        try migrate(host, missingIsError: true, passwords: &passwords, store: store, in: context, checkpoint: { _ in })
    }

    @StoreActor
    private func keepUnusedPasswords(in context: ModelContext, report: inout Report) throws {
        let unused = try context.fetch(FetchDescriptor<Identity>()).filter {
            $0.kind == .password && $0.hosts.isEmpty && $0.secret != nil
        }
        guard !unused.isEmpty else { return }
        for identity in unused {
            context.insert(SavedPassword(
                id: identity.id, name: identity.name, username: identity.username,
                secretRef: identity.secret?.ref, createdAt: identity.createdAt))
            context.delete(identity)
        }
        try StoreSupport.save(context)
        report.keptPasswords += unused.count
    }

    @StoreActor
    private static func migrate(
        _ host: Host,
        missingIsError: Bool,
        passwords: inout [UUID: String?],
        store: any SecretStore,
        in context: ModelContext,
        checkpoint: @Sendable (Checkpoint) throws -> Void
    ) throws {
        let identity = host.identity
        let username = host.effectiveUsername
        let method = host.authMethod
        if identity?.kind == .password, case .password(let oldRef) = identity?.secret, let identity {
            let value: String?
            if let cached = passwords[identity.id] {
                value = cached
            } else {
                value = try store.load(oldRef)
                passwords[identity.id] = value
            }
            if let value {
                host.passwordRef = try copy(value, store: store, in: context, checkpoint: checkpoint)
            } else if missingIsError {
                throw StoreError.secretMissing
            }
        }
        host.username = username
        host.authMethodRaw = method.rawValue
        try StoreSupport.save(context)
        try checkpoint(.afterHostSave)
    }

    /// Writes `value` under a new staged reference and returns it once it reads back equal. The
    /// caller saves the reference on the host, which also removes the ledger row.
    @StoreActor
    private static func copy(
        _ value: String, store: any SecretStore, in context: ModelContext, checkpoint: @Sendable (Checkpoint) throws -> Void
    ) throws -> UUID {
        let ref = UUID()
        StoreSupport.insertLedger([ref], state: .staged, in: context)
        try StoreSupport.save(context)
        try checkpoint(.afterStage)
        do {
            try store.save(value, ref: ref)
            try checkpoint(.afterWrite)
            guard try store.load(ref) == value else { throw StoreError.secretWriteFailed }
        } catch let interrupted as Interrupted {
            throw interrupted
        } catch {
            StoreSupport.discardStaged([ref], store: store, in: context)
            throw error
        }
        try checkpoint(.afterVerify)
        try StoreSupport.removeLedger([ref], in: context)
        return ref
    }

    @StoreActor
    private func retireIdentities(in context: ModelContext, report: inout Report) throws {
        let done = try context.fetch(FetchDescriptor<Identity>()).filter { identity in
            identity.kind != .key && identity.hosts.allSatisfy(\.isCredentialMigrated)
        }
        guard !done.isEmpty else { return }
        var retired: [UUID] = []
        for identity in done {
            for host in identity.hosts { host.identity = nil }
            retired += [identity.secret?.ref, identity.passphraseRef].compactMap { $0 }
            context.delete(identity)
        }
        StoreSupport.insertLedger(retired, state: .retired, in: context)
        try StoreSupport.save(context)
        report.removedIdentities += done.count
        try checkpoint(.afterRetireSave)
        var deleted: [UUID] = []
        for ref in retired {
            do {
                try secrets.delete(ref)
                deleted.append(ref)
            } catch {
                report.failed += 1
            }
        }
        try checkpoint(.afterDelete)
        try StoreSupport.removeLedger(deleted, in: context)
        try StoreSupport.save(context)
    }
}
