import Foundation
import SwiftData

/// A saved password that belongs to no host: a password identity of schema version 3 that no
/// host used, or the password of a host that an AI client moved to another address. The user can
/// view, copy or delete it; nothing connects with it.
@Model
public final class SavedPassword {
    @Attribute(.unique) public var id: UUID = UUID()
    public var name: String = ""
    public var username: String = ""
    public var secretRef: UUID? = nil
    public var createdAt: Date = Date()

    public init(id: UUID = UUID(), name: String = "", username: String = "", secretRef: UUID? = nil, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.username = username
        self.secretRef = secretRef
        self.createdAt = createdAt
    }
}

public struct SavedPasswordSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let username: String
    public let hasSecret: Bool
    public let createdAt: Date

    public init(id: UUID, name: String, username: String, hasSecret: Bool, createdAt: Date) {
        self.id = id
        self.name = name
        self.username = username
        self.hasSecret = hasSecret
        self.createdAt = createdAt
    }

    public init(_ saved: SavedPassword) {
        self.init(
            id: saved.id, name: saved.name, username: saved.username, hasSecret: saved.secretRef != nil,
            createdAt: saved.createdAt)
    }
}

public protocol SavedPasswordRepository: Sendable {
    @StoreActor func list() throws -> [SavedPasswordSnapshot]
    @StoreActor func password(for id: UUID) throws -> String?
    /// Deletes the entry and its Keychain item.
    @StoreActor func delete(_ id: UUID) throws
}

public struct LiveSavedPasswordRepository: SavedPasswordRepository {
    private let container: ModelContainer
    private let secrets: any SecretStore

    public init(container: ModelContainer, secretStore: any SecretStore) {
        self.container = container
        self.secrets = secretStore
    }

    public func list() throws -> [SavedPasswordSnapshot] {
        let context = ModelContext(container)
        return try context.fetch(FetchDescriptor<SavedPassword>())
            .sorted { ($0.createdAt, $0.name, $0.id.uuidString) < ($1.createdAt, $1.name, $1.id.uuidString) }
            .map(SavedPasswordSnapshot.init)
    }

    public func password(for id: UUID) throws -> String? {
        let context = ModelContext(container)
        let saved = try Self.saved(in: context, id: id)
        guard let ref = saved.secretRef else { return nil }
        guard let value = try secrets.load(ref) else { throw StoreError.secretMissing }
        return value
    }

    public func delete(_ id: UUID) throws {
        let context = ModelContext(container)
        let saved = try Self.saved(in: context, id: id)
        let retired = [saved.secretRef].compactMap { $0 }
        StoreSupport.insertLedger(retired, state: .retired, in: context)
        context.delete(saved)
        try StoreSupport.save(context)
        try StoreSupport.deleteRetired(retired, store: secrets, in: context)
    }

    @StoreActor
    static func saved(in context: ModelContext, id: UUID) throws -> SavedPassword {
        let all = try context.fetch(FetchDescriptor<SavedPassword>())
        guard let saved = all.first(where: { $0.id == id }) else { throw StoreError.recordNotFound }
        return saved
    }
}
