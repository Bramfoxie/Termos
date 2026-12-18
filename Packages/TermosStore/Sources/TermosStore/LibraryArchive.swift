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
    public var identities: [IdentitySnapshot]
    public var forwards: [ForwardSnapshot]
    public var routes: [ArchivedRoute]

    public init(
        folders: [FolderSnapshot] = [],
        hosts: [HostSnapshot] = [],
        identities: [IdentitySnapshot] = [],
        forwards: [ForwardSnapshot] = [],
        routes: [ArchivedRoute] = []
    ) {
        self.folders = folders
        self.hosts = hosts
        self.identities = identities
        self.forwards = forwards
        self.routes = routes
    }
}

@StoreActor
public protocol LibraryArchiveRepository: Sendable {
    func snapshot() throws -> LibraryArchive
    func credentials(for id: UUID, in secrets: any SecretStore) throws -> IdentityCredentials

    /// Upserts the supplied records in one store save and compensates credential writes on failure.
    /// The caller validates the batch against a snapshot in the same StoreActor turn.
    func restore(_ archive: LibraryArchive, credentials: [UUID: IdentityCredentials], in secrets: any SecretStore) throws
}

public enum LibraryRestoreError: Error, Equatable {
    case store
    case secretStore
    case secretRollback
}
