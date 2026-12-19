import Foundation
import SwiftData

public struct LiveLibraryArchiveRepository: LibraryArchiveRepository {
    private let container: ModelContainer
    private let commit: @StoreActor @Sendable (ModelContext) throws -> Void

    public nonisolated init(container: ModelContainer) {
        self.init(container: container, commit: StoreSupport.save)
    }

    nonisolated init(container: ModelContainer, commit: @escaping @StoreActor @Sendable (ModelContext) throws -> Void) {
        self.container = container
        self.commit = commit
    }

    public func snapshot() throws -> LibraryArchive {
        let context = ModelContext(container)
        return try LibraryArchive(
            folders: context.fetch(FetchDescriptor<Folder>()).map(FolderSnapshot.init),
            hosts: context.fetch(FetchDescriptor<Host>()).map(HostSnapshot.init),
            keys: LiveKeyRepository.keys(in: context).map(KeySnapshot.init),
            savedPasswords: context.fetch(FetchDescriptor<SavedPassword>()).map(SavedPasswordSnapshot.init),
            forwards: context.fetch(FetchDescriptor<Forward>()).map(LiveForwardRepository.snapshot),
            routes: context.fetch(FetchDescriptor<NetworkRoute>()).map { ArchivedRoute(NetworkRouteSnapshot($0)) }
        )
    }

    public func secrets(of archive: LibraryArchive, in secrets: any SecretStore) throws -> ArchiveSecrets {
        var result = ArchiveSecrets()
        let hosts = LiveHostRepository(container: container, secretStore: secrets)
        for host in archive.hosts where host.hasPassword {
            try Task.checkCancellation()
            result.hostPasswords[host.id] = try hosts.password(for: host.id)
        }
        let keys = LiveKeyRepository(container: container, secretStore: secrets)
        for key in archive.keys where key.hasPrivateKey {
            try Task.checkCancellation()
            result.keys[key.id] = try keys.secrets(for: key.id)
        }
        let saved = LiveSavedPasswordRepository(container: container, secretStore: secrets)
        for entry in archive.savedPasswords where entry.hasSecret {
            try Task.checkCancellation()
            result.savedPasswords[entry.id] = try saved.password(for: entry.id)
        }
        return result
    }

    public func restore(_ archive: LibraryArchive, secrets: ArchiveSecrets, in store: any SecretStore) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var staged: [UUID] = []
        var retired = Set<UUID>()
        do {
            try update(archive, secrets: secrets, in: context, store: store, staged: &staged, retired: &retired)
            retired.subtract(try StoreSupport.referencedSecrets(in: context))
            StoreSupport.insertLedger(Array(retired), state: .retired, in: context)
            try commit(context)
        } catch {
            context.rollback()
            var rollbackFailed = false
            for ref in staged.reversed() {
                do { try store.delete(ref) }
                catch { rollbackFailed = true }
            }
            if rollbackFailed { throw LibraryRestoreError.secretRollback }
            throw (error as? LibraryRestoreError) ?? .store
        }
    }

    private func update(
        _ archive: LibraryArchive,
        secrets: ArchiveSecrets,
        in context: ModelContext,
        store: any SecretStore,
        staged: inout [UUID],
        retired: inout Set<UUID>
    ) throws {
        var folders = try index(Folder.self, in: context)
        var sections = try index(FolderSection.self, in: context)
        var keys = Dictionary(try LiveKeyRepository.keys(in: context).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var hosts = try index(Host.self, in: context)
        let saved = try index(SavedPassword.self, in: context)
        let forwards = try index(Forward.self, in: context)
        let routes = try index(NetworkRoute.self, in: context)

        for record in archive.folders {
            let folder = folders[record.id] ?? insert(Folder(id: record.id), in: context)
            folder.name = record.name
            folder.symbol = record.symbol
            folder.color = record.color
            folder.kind = record.kind
            folder.sortIndex = record.sortIndex
            folder.createdAt = record.createdAt
            folders[record.id] = folder
            restoreSections(record.kind == .hosts ? record.sections : [], of: folder, in: context, index: &sections)
        }

        for record in archive.keys {
            let key = keys[record.id] ?? insert(Identity(id: record.id, kind: .key), in: context)
            key.name = record.name
            key.kind = .key
            key.sortIndex = record.sortIndex
            key.createdAt = record.createdAt
            if let value = secrets.keys[record.id] {
                if let ref = key.secret?.ref { retired.insert(ref) }
                if let ref = key.passphraseRef { retired.insert(ref) }
                key.secret = .privateKey(try write(value.privateKey, in: store, staged: &staged))
                key.passphraseRef = try value.passphrase.map { try write($0, in: store, staged: &staged) }
                key.publicKeyFingerprint = record.publicKeyFingerprint
                key.keyType = record.keyType
            } else if key.secret == nil {
                key.publicKeyFingerprint = record.publicKeyFingerprint
                key.keyType = record.keyType
            }
            keys[record.id] = key
        }

        for record in archive.savedPasswords {
            let entry = saved[record.id] ?? insert(SavedPassword(id: record.id), in: context)
            entry.name = record.name
            entry.username = record.username
            entry.createdAt = record.createdAt
            if let value = secrets.savedPasswords[record.id] {
                if let ref = entry.secretRef { retired.insert(ref) }
                entry.secretRef = try write(value, in: store, staged: &staged)
            }
        }

        for record in archive.hosts {
            let host: Host
            if let existing = hosts[record.id] {
                host = existing
                if !host.isCredentialMigrated {
                    do {
                        try CredentialMigration.migrateForEdit(host, store: store, in: context)
                    } catch {
                        throw LibraryRestoreError.secretStore
                    }
                }
            } else {
                host = insert(Host(id: record.id), in: context)
            }
            host.label = record.label
            host.hostname = record.hostname
            host.port = record.port
            host.folder = try resolve(record.folderID, in: folders)
            host.section = record.sectionID.flatMap { sections[$0] }
            host.username = record.username
            host.authMethodRaw = record.authMethod.rawValue
            let key = record.authMethod == .key ? try resolve(record.keyID, in: keys) : nil
            if record.authMethod == .key, key == nil { throw LibraryRestoreError.store }
            if key != nil || host.identity?.kind == .key { host.identity = key }
            if let value = secrets.hostPasswords[record.id] {
                if let ref = host.passwordRef { retired.insert(ref) }
                host.passwordRef = try write(value, in: store, staged: &staged)
            } else if record.authMethod != .password, let ref = host.passwordRef {
                retired.insert(ref)
                host.passwordRef = nil
            }
            host.symbol = record.symbol
            host.tint = record.tint
            host.paletteID = record.paletteID
            host.fontFamily = record.fontFamily
            host.fontSize = record.fontSize
            host.startupCommand = record.startupCommand
            host.aiVisible = record.aiVisible
            host.aiConfirmation = record.aiConfirmation
            host.aiTab = record.aiTab
            host.isPinned = record.isPinned
            host.pinOrder = record.pinOrder
            host.detectedOS = record.detectedOS
            host.sortIndex = record.sortIndex
            host.createdAt = record.createdAt
            host.lastConnectedAt = record.lastConnectedAt
            hosts[record.id] = host
        }
        for record in archive.hosts {
            hosts[record.id]?.jumpHost = try resolve(record.jumpHostID, in: hosts)
        }
        // A host whose section is not one of its folder's after the restore, such as a new host
        // added to a folder that kept its own sections, goes to no section.
        for host in hosts.values where host.section != nil && host.section?.folder?.id != host.folder?.id {
            host.section = nil
        }

        for record in archive.forwards {
            guard let host = hosts[record.hostID], let rules = Forward.encodeRules(record.rules) else {
                throw LibraryRestoreError.store
            }
            let forward = forwards[record.id] ?? insert(Forward(id: record.id, host: host), in: context)
            forward.name = record.name
            forward.kind = record.kind
            forward.rulesData = rules
            forward.host = host
            forward.folder = try resolve(record.folderID, in: folders)
            forward.enabled = record.enabled
            forward.autoStart = record.autoStart
            forward.tint = record.tint
            forward.sortIndex = record.sortIndex
            forward.createdAt = record.createdAt
            forward.lastConnectedAt = record.lastConnectedAt
        }

        for record in archive.routes {
            let route = routes[record.id] ?? insert(NetworkRoute(id: record.id), in: context)
            route.name = record.name
            route.enabled = false
            route.destinationKind = record.destinationKind
            route.host = try resolve(record.hostID, in: hosts)
            route.address = record.address
            route.via = record.via
            route.interfaceData = Data()
            route.replacesExisting = false
            route.sortIndex = record.sortIndex
            route.createdAt = record.createdAt
        }
    }

    /// Gives `folder` exactly the sections of `records`. Sections it loses are deleted; their
    /// hosts stay in the folder without a section.
    private func restoreSections(
        _ records: [FolderSectionSnapshot], of folder: Folder, in context: ModelContext,
        index sections: inout [UUID: FolderSection]
    ) {
        let kept = Set(records.map(\.id))
        for section in folder.sections where !kept.contains(section.id) {
            for host in section.hosts { host.section = nil }
            sections[section.id] = nil
            context.delete(section)
        }
        for record in records {
            let section = sections[record.id] ?? insert(FolderSection(id: record.id), in: context)
            section.title = record.title
            section.sortIndex = record.sortIndex
            section.isCollapsed = record.isCollapsed
            section.createdAt = record.createdAt
            section.folder = folder
            sections[record.id] = section
        }
    }

    private func index<T: PersistentModel & Identifiable>(
        _ type: T.Type, in context: ModelContext
    ) throws -> [UUID: T] where T.ID == UUID {
        try Dictionary(context.fetch(FetchDescriptor<T>()).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func insert<T: PersistentModel>(_ record: T, in context: ModelContext) -> T {
        context.insert(record)
        return record
    }

    private func resolve<T>(_ id: UUID?, in records: [UUID: T]) throws -> T? {
        guard let id else { return nil }
        guard let record = records[id] else { throw LibraryRestoreError.store }
        return record
    }

    private func write(_ secret: String, in secrets: any SecretStore, staged: inout [UUID]) throws -> UUID {
        let ref = UUID()
        do {
            guard try secrets.load(ref) == nil else { throw LibraryRestoreError.secretStore }
            staged.append(ref)
            guard try secrets.save(secret, ref: ref) == ref else { throw LibraryRestoreError.secretStore }
            return ref
        } catch {
            throw LibraryRestoreError.secretStore
        }
    }
}
