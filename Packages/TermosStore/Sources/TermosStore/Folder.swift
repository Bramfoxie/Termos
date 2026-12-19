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
    public var colorName: String? = nil
    public var kindRaw: Int = FolderKind.hosts.rawValue
    public var sortIndex: Int = 0
    public var createdAt: Date = Date()

    @Relationship(deleteRule: .nullify, inverse: \Host.folder)
    public var hosts: [Host] = []
    @Relationship(deleteRule: .nullify, inverse: \Forward.folder)
    public var forwards: [Forward] = []
    @Relationship(deleteRule: .cascade, inverse: \FolderSection.folder)
    public var sections: [FolderSection] = []

    public init(
        id: UUID = UUID(),
        name: String = "",
        symbol: String = "folder.fill",
        color: TintName? = nil,
        kind: FolderKind = .hosts,
        sortIndex: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.colorName = color?.rawValue
        self.kindRaw = kind.rawValue
        self.sortIndex = sortIndex
        self.createdAt = createdAt
    }

    public var kind: FolderKind {
        get { FolderKind(rawValue: kindRaw) ?? .hosts }
        set { kindRaw = newValue.rawValue }
    }

    public var color: TintName? {
        get { colorName.flatMap(TintName.init(rawValue:)) }
        set { colorName = newValue?.rawValue }
    }

    var orderedSections: [FolderSection] {
        sections.sorted { ($0.sortIndex, $0.createdAt, $0.id.uuidString) < ($1.sortIndex, $1.createdAt, $1.id.uuidString) }
    }
}

/// A titled part of a host folder. A host of the folder belongs to one section or to none.
@Model
public final class FolderSection {
    @Attribute(.unique) public var id: UUID = UUID()
    public var title: String = ""
    public var sortIndex: Int = 0
    public var isCollapsed: Bool = false
    public var createdAt: Date = Date()

    public var folder: Folder? = nil
    @Relationship(deleteRule: .nullify, inverse: \Host.section)
    public var hosts: [Host] = []

    public init(
        id: UUID = UUID(),
        title: String = "",
        sortIndex: Int = 0,
        isCollapsed: Bool = false,
        createdAt: Date = Date(),
        folder: Folder? = nil
    ) {
        self.id = id
        self.title = title
        self.sortIndex = sortIndex
        self.isCollapsed = isCollapsed
        self.createdAt = createdAt
        self.folder = folder
    }
}

public struct FolderSectionSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let title: String
    public let sortIndex: Int
    public let isCollapsed: Bool
    public let createdAt: Date

    public init(id: UUID, title: String, sortIndex: Int, isCollapsed: Bool = false, createdAt: Date) {
        self.id = id
        self.title = title
        self.sortIndex = sortIndex
        self.isCollapsed = isCollapsed
        self.createdAt = createdAt
    }

    public init(_ section: FolderSection) {
        self.init(
            id: section.id, title: section.title, sortIndex: section.sortIndex,
            isCollapsed: section.isCollapsed, createdAt: section.createdAt)
    }
}

public struct FolderSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let symbol: String
    public let color: TintName?
    public let kind: FolderKind
    public let sortIndex: Int
    public let createdAt: Date
    /// The sections of a host folder in order. Always empty for a forward folder.
    public let sections: [FolderSectionSnapshot]

    public init(
        id: UUID,
        name: String,
        symbol: String,
        color: TintName? = nil,
        kind: FolderKind,
        sortIndex: Int,
        createdAt: Date,
        sections: [FolderSectionSnapshot] = []
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.color = color
        self.kind = kind
        self.sortIndex = sortIndex
        self.createdAt = createdAt
        self.sections = sections
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, symbol, color, kind, sortIndex, createdAt, sections
    }

    /// Backups written before sections existed have no `sections` key.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        symbol = try container.decode(String.self, forKey: .symbol)
        color = try container.decodeIfPresent(TintName.self, forKey: .color)
        kind = try container.decode(FolderKind.self, forKey: .kind)
        sortIndex = try container.decode(Int.self, forKey: .sortIndex)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        sections = try container.decodeIfPresent([FolderSectionSnapshot].self, forKey: .sections) ?? []
    }

    public func section(_ id: UUID?) -> FolderSectionSnapshot? {
        guard let id else { return nil }
        return sections.first { $0.id == id }
    }

    public init(_ folder: Folder) {
        self.init(
            id: folder.id,
            name: folder.name,
            symbol: folder.symbol,
            color: folder.color,
            kind: folder.kind,
            sortIndex: folder.sortIndex,
            createdAt: folder.createdAt,
            sections: folder.orderedSections.map(FolderSectionSnapshot.init)
        )
    }
}
