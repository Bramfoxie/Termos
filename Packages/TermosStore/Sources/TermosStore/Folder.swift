import Foundation
import SwiftData

public enum FolderKind: Int, Codable, Sendable, CaseIterable {
    case hosts = 0
    case forwards = 1
}

@Model
public final class Folder {
    @Attribute(.unique) public var id: UUID = UUID()
    public var name: String = ""
    public var symbol: String = "folder.fill"
    public var kindRaw: Int = FolderKind.hosts.rawValue
    public var sortIndex: Int = 0
    public var createdAt: Date = Date()

    @Relationship(deleteRule: .nullify, inverse: \Host.folder)
    public var hosts: [Host] = []
    @Relationship(deleteRule: .nullify, inverse: \Forward.folder)
    public var forwards: [Forward] = []

    public init(
        id: UUID = UUID(),
        name: String = "",
        symbol: String = "folder.fill",
        kind: FolderKind = .hosts,
        sortIndex: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.kindRaw = kind.rawValue
        self.sortIndex = sortIndex
        self.createdAt = createdAt
    }

    public var kind: FolderKind {
        get { FolderKind(rawValue: kindRaw) ?? .hosts }
        set { kindRaw = newValue.rawValue }
    }
}

public struct FolderSnapshot: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let symbol: String
    public let kind: FolderKind
    public let sortIndex: Int
    public let createdAt: Date

    public init(
        id: UUID,
        name: String,
        symbol: String,
        kind: FolderKind,
        sortIndex: Int,
        createdAt: Date
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.kind = kind
        self.sortIndex = sortIndex
        self.createdAt = createdAt
    }

    public init(_ folder: Folder) {
        self.init(
            id: folder.id,
            name: folder.name,
            symbol: folder.symbol,
            kind: folder.kind,
            sortIndex: folder.sortIndex,
            createdAt: folder.createdAt
        )
    }
}
