import Foundation

public protocol SecretStore: Sendable {
    @discardableResult
    func save(_ secret: String, ref: UUID) throws -> UUID
    func load(_ ref: UUID) throws -> String?
    func delete(_ ref: UUID) throws
    func listReferences() throws -> Set<UUID>
    func creationDate(of ref: UUID) throws -> Date?
}
