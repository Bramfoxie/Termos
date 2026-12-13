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
}

public struct LiveFolderRepository: FolderRepository {
    private let container: ModelContainer
    private let secrets: any SecretStore

    public init(container: ModelContainer, secretStore: any SecretStore) {
        self.container = container
        self.secrets = secretStore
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
}
