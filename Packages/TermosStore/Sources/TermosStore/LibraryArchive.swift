import Foundation
import SwiftData

public struct ArchivedRoute: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let destinationKind: RouteDestinationKind
    public let hostID: UUID?
    public let address: String
    public let via: RouteVia
    public let sortIndex: Int
    public let createdAt: Date

    public init(_ snapshot: NetworkRouteSnapshot) {
        id = snapshot.id
        name = snapshot.name
        destinationKind = snapshot.destinationKind
        hostID = snapshot.hostID
        address = snapshot.address
        via = snapshot.via
        sortIndex = snapshot.sortIndex
        createdAt = snapshot.createdAt
    }
}

public struct LibraryArchive: Codable, Sendable, Equatable {
    public var folders: [FolderSnapshot]
    public var hosts: [HostSnapshot]
    public var keys: [KeySnapshot]
    public var savedPasswords: [SavedPasswordSnapshot]
    public var forwards: [ForwardSnapshot]
    public var routes: [ArchivedRoute]

    public init(
        folders: [FolderSnapshot] = [],
        hosts: [HostSnapshot] = [],
        keys: [KeySnapshot] = [],
        savedPasswords: [SavedPasswordSnapshot] = [],
        forwards: [ForwardSnapshot] = [],
        routes: [ArchivedRoute] = []
    ) {
        self.folders = folders
        self.hosts = hosts
        self.keys = keys
        self.savedPasswords = savedPasswords
        self.forwards = forwards
        self.routes = routes
    }
}

/// The secrets of the records of a `LibraryArchive`, by record id.
public struct ArchiveSecrets: Codable, Sendable, Equatable {
    public var hostPasswords: [UUID: String]
    public var keys: [UUID: KeySecrets]
    public var savedPasswords: [UUID: String]

    public init(hostPasswords: [UUID: String] = [:], keys: [UUID: KeySecrets] = [:], savedPasswords: [UUID: String] = [:]) {
        self.hostPasswords = hostPasswords
        self.keys = keys
        self.savedPasswords = savedPasswords
    }

    public var isEmpty: Bool { hostPasswords.isEmpty && keys.isEmpty && savedPasswords.isEmpty }
    public var count: Int { hostPasswords.count + keys.count + savedPasswords.count }
}

extension ArchiveSecrets: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "ArchiveSecrets(hostPasswords: \(hostPasswords.count), keys: \(keys.count), savedPasswords: \(savedPasswords.count))"
    }

    public var debugDescription: String { description }
}

@StoreActor
public protocol LibraryArchiveRepository: Sendable {
    func snapshot() throws -> LibraryArchive
    /// Reads every saved secret of `archive`'s records. Throws what the secret store throws.
    func secrets(of archive: LibraryArchive, in secrets: any SecretStore) throws -> ArchiveSecrets

    /// Upserts the supplied records in one store save and compensates credential writes on failure.
    /// The caller validates the batch against a snapshot in the same StoreActor turn. A record
    /// without a secret in `secrets` keeps the one it has, unless its new state allows none.
    func restore(_ archive: LibraryArchive, secrets: ArchiveSecrets, in store: any SecretStore) throws
}

public enum LibraryRestoreError: Error, Equatable {
    case store
    case secretStore
    case secretRollback
}
