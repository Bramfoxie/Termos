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
            identities: context.fetch(FetchDescriptor<Identity>()).map(IdentitySnapshot.init),
            forwards: context.fetch(FetchDescriptor<Forward>()).map(LiveForwardRepository.snapshot),
            routes: context.fetch(FetchDescriptor<NetworkRoute>()).map { ArchivedRoute(NetworkRouteSnapshot($0)) }
        )
    }

    public func credentials(for id: UUID, in secrets: any SecretStore) throws -> IdentityCredentials {
        try LiveIdentityRepository(container: container, secretStore: secrets).credentials(for: id)
    }

    public func restore(
        _ archive: LibraryArchive, credentials: [UUID: IdentityCredentials], in secrets: any SecretStore
    ) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var staged: [UUID] = []
        var retired = Set<UUID>()
        do {
            try update(archive, credentials: credentials, in: context, secrets: secrets, staged: &staged, retired: &retired)
            let identities = try context.fetch(FetchDescriptor<Identity>())
            for identity in identities {
                if let ref = identity.secret?.ref { retired.remove(ref) }
                if let ref = identity.passphraseRef { retired.remove(ref) }
            }
            StoreSupport.insertLedger(Array(retired), state: .retired, in: context)
            try commit(context)
        } catch {
            context.rollback()
            var rollbackFailed = false
            for ref in staged.reversed() {
                do { try secrets.delete(ref) }
                catch { rollbackFailed = true }
            }
            if rollbackFailed { throw LibraryRestoreError.secretRollback }
            throw (error as? LibraryRestoreError) ?? .store
        }
    }

    private func update(
        _ archive: LibraryArchive,
        credentials: [UUID: IdentityCredentials],
        in context: ModelContext,
        secrets: any SecretStore,
        staged: inout [UUID],
        retired: inout Set<UUID>
    ) throws {
        var folders = try index(Folder.self, in: context)
        var identities = try index(Identity.self, in: context)
        var hosts = try index(Host.self, in: context)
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
        }

        for record in archive.identities {
            let identity = identities[record.id] ?? insert(Identity(id: record.id), in: context)
            identity.name = record.name
            identity.username = record.username
            if credentials[record.id] != nil || identity.kind != record.kind || identity.secret?.kind != .key {
                identity.publicKeyFingerprint = record.publicKeyFingerprint
                identity.keyType = record.keyType
            }
            identity.sortIndex = record.sortIndex
            identity.createdAt = record.createdAt
            if let value = credentials[record.id] {
                retire(identity, into: &retired)
                identity.secret = nil
                identity.passphraseRef = nil
                if let password = value.password {
                    identity.secret = .password(try write(password, in: secrets, staged: &staged))
                }
                if let privateKey = value.privateKey {
                    identity.secret = .privateKey(try write(privateKey, in: secrets, staged: &staged))
                }
                if let passphrase = value.passphrase {
                    identity.passphraseRef = try write(passphrase, in: secrets, staged: &staged)
                }
            } else if identity.kind != record.kind {
                retire(identity, into: &retired)
                identity.secret = nil
                identity.passphraseRef = nil
            }
            identity.kind = record.kind
            identities[record.id] = identity
        }

        for record in archive.hosts {
            let host = hosts[record.id] ?? insert(Host(id: record.id), in: context)
            host.label = record.label
            host.hostname = record.hostname
            host.port = record.port
            host.folder = try resolve(record.folderID, in: folders)
            host.identity = try resolve(record.identityID, in: identities)
            host.usernameOverride = record.usernameOverride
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

    private func retire(_ identity: Identity, into refs: inout Set<UUID>) {
        if let ref = identity.secret?.ref { refs.insert(ref) }
        if let ref = identity.passphraseRef { refs.insert(ref) }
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
