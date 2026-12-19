import Foundation
import SwiftData

public struct NewFolder: Sendable {
    public var id: UUID
    public var name: String
    public var symbol: String
    public var color: TintName?
    public var kind: FolderKind

    public init(
        id: UUID = UUID(),
        name: String,
        symbol: String = "folder.fill",
        color: TintName? = nil,
        kind: FolderKind
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.color = color
        self.kind = kind
    }
}

public struct FolderEdit: Sendable {
    public var name: String
    public var symbol: String
    public var color: TintName?

    public init(name: String, symbol: String = "folder.fill", color: TintName? = nil) {
        self.name = name
        self.symbol = symbol
        self.color = color
    }
}

public protocol FolderRepository: Sendable {
    @StoreActor func list(kind: FolderKind?) throws -> [FolderSnapshot]
    @StoreActor func get(_ id: UUID) throws -> FolderSnapshot
    @StoreActor func create(_ input: NewFolder) throws -> FolderSnapshot
    @StoreActor func update(_ id: UUID, _ edit: FolderEdit) throws -> FolderSnapshot
    @StoreActor func delete(_ id: UUID) throws
    @StoreActor func reorder(_ ids: [UUID]) throws -> [FolderSnapshot]
    /// Adds a section after the last one of the host folder `folderID`.
    @StoreActor func createSection(in folderID: UUID, title: String) throws -> FolderSectionSnapshot
    @StoreActor func renameSection(_ id: UUID, title: String) throws -> FolderSectionSnapshot
    @StoreActor func setSectionCollapsed(_ collapsed: Bool, for id: UUID) throws -> FolderSectionSnapshot
    /// Orders the sections of `folderID`. `ids` must be exactly its sections.
    @StoreActor func reorderSections(in folderID: UUID, _ ids: [UUID]) throws -> [FolderSectionSnapshot]
    /// Deletes the section. Its hosts stay in the folder without a section.
    @StoreActor func deleteSection(_ id: UUID) throws
}

public struct LiveFolderRepository: FolderRepository {
    private let container: ModelContainer

    public init(container: ModelContainer) {
        self.container = container
    }

    public func list(kind: FolderKind?) throws -> [FolderSnapshot] {
        let context = ModelContext(container)
        let folders = try context.fetch(FetchDescriptor<Folder>())
        return folders
            .filter { kind == nil || $0.kind == kind }
            .sorted { ($0.sortIndex, $0.createdAt, $0.id.uuidString) < ($1.sortIndex, $1.createdAt, $1.id.uuidString) }
            .map(FolderSnapshot.init)
    }

    public func get(_ id: UUID) throws -> FolderSnapshot {
        let context = ModelContext(container)
        return FolderSnapshot(try StoreSupport.folder(in: context, id: id))
    }

    public func create(_ input: NewFolder) throws -> FolderSnapshot {
        let context = ModelContext(container)
        let name = try StoreValidation.label(input.name)
        let folders = try context.fetch(FetchDescriptor<Folder>())
        guard !folders.contains(where: { $0.id == input.id }) else { throw StoreError.saveFailed }
        let folder = Folder(
            id: input.id,
            name: name,
            symbol: input.symbol.trimmingCharacters(in: .whitespacesAndNewlines),
            color: input.color,
            kind: input.kind,
            sortIndex: StoreSupport.nextSortIndex(folders.map(\.sortIndex))
        )
        if folder.symbol.isEmpty { folder.symbol = "folder.fill" }
        context.insert(folder)
        try StoreSupport.save(context)
        return FolderSnapshot(folder)
    }

    public func update(_ id: UUID, _ edit: FolderEdit) throws -> FolderSnapshot {
        let context = ModelContext(container)
        let folder = try StoreSupport.folder(in: context, id: id)
        folder.name = try StoreValidation.label(edit.name)
        let symbol = edit.symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        folder.symbol = symbol.isEmpty ? "folder.fill" : symbol
        folder.color = edit.color
        try StoreSupport.save(context)
        return FolderSnapshot(folder)
    }

    public func delete(_ id: UUID) throws {
        let context = ModelContext(container)
        let folder = try StoreSupport.folder(in: context, id: id)
        context.delete(folder)
        try StoreSupport.save(context)
    }

    public func reorder(_ ids: [UUID]) throws -> [FolderSnapshot] {
        let context = ModelContext(container)
        let folders = try context.fetch(FetchDescriptor<Folder>())
        try StoreSupport.reorder(folders, ids: ids, idOf: \.id, setIndex: { $0.sortIndex = $1 })
        try StoreSupport.save(context)
        return try list(kind: nil)
    }

    public func createSection(in folderID: UUID, title: String) throws -> FolderSectionSnapshot {
        let context = ModelContext(container)
        guard let folder = try StoreSupport.folderChecked(in: context, id: folderID, kind: .hosts) else {
            throw StoreError.unknownFolder
        }
        let section = FolderSection(
            title: try StoreValidation.label(title),
            sortIndex: StoreSupport.nextSortIndex(folder.sections.map(\.sortIndex)),
            folder: folder)
        context.insert(section)
        try StoreSupport.save(context)
        return FolderSectionSnapshot(section)
    }

    public func renameSection(_ id: UUID, title: String) throws -> FolderSectionSnapshot {
        let context = ModelContext(container)
        let section = try StoreSupport.section(in: context, id: id)
        section.title = try StoreValidation.label(title)
        try StoreSupport.save(context)
        return FolderSectionSnapshot(section)
    }

    public func setSectionCollapsed(_ collapsed: Bool, for id: UUID) throws -> FolderSectionSnapshot {
        let context = ModelContext(container)
        let section = try StoreSupport.section(in: context, id: id)
        section.isCollapsed = collapsed
        try StoreSupport.save(context)
        return FolderSectionSnapshot(section)
    }

    public func reorderSections(in folderID: UUID, _ ids: [UUID]) throws -> [FolderSectionSnapshot] {
        let context = ModelContext(container)
        let folder = try StoreSupport.folder(in: context, id: folderID)
        try StoreSupport.reorder(folder.sections, ids: ids, idOf: \.id, setIndex: { $0.sortIndex = $1 })
        try StoreSupport.save(context)
        return folder.orderedSections.map(FolderSectionSnapshot.init)
    }

    public func deleteSection(_ id: UUID) throws {
        let context = ModelContext(container)
        let section = try StoreSupport.section(in: context, id: id)
        for host in section.hosts { host.section = nil }
        context.delete(section)
        try StoreSupport.save(context)
    }
}
