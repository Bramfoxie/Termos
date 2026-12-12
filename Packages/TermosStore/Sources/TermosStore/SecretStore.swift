import Foundation

public protocol SecretStore: Sendable {
    @discardableResult
    func save(_ secret: String, ref: UUID) throws -> UUID
    func load(_ ref: UUID) -> String?
    func delete(_ ref: UUID)
    func listReferences() throws -> Set<UUID>
}
