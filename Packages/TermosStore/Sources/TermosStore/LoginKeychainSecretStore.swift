import Foundation

/// Secrets in the login Keychain, the file-based keychain every build can use.
///
/// After the app is rebuilt its code signature differs, and macOS asks the user to allow access to
/// each stored item. A refused or unanswered request surfaces as `StoreError.secretAccessDenied`.
public struct LoginKeychainSecretStore: SecretStore {
    private let items: KeychainItems

    public init(service: String) {
        self.init(service: service, client: SystemKeychainClient())
    }

    init(service: String, client: any KeychainClient) {
        items = KeychainItems(service: service, domain: .login, client: client)
    }

    @discardableResult
    public func save(_ secret: String, ref: UUID) throws -> UUID {
        try items.save(secret, ref: ref)
        return ref
    }

    public func load(_ ref: UUID) throws -> String? { try items.load(ref) }
    public func delete(_ ref: UUID) throws { try items.delete(ref) }
    public func listReferences() throws -> Set<UUID> { try items.listReferences() }
    public func creationDate(of ref: UUID) throws -> Date? { try items.creationDate(of: ref) }
}
