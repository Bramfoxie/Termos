import Foundation
import os
import Security
import TermosCore

enum KeychainDomain: Sendable {
    /// Needs an application identifier entitlement, which ad hoc signed builds do not have.
    case dataProtection
    /// The file-based login keychain.
    case login
}

/// Generic password items of one service in one keychain domain.
///
/// Every query names the service, so no call reads, lists or changes an item of another service.
struct KeychainItems: Sendable {
    let service: String
    let domain: KeychainDomain
    let client: any KeychainClient

    private static var log: Logger { AppLog(category: .store).logger }

    func save(_ secret: String, ref: UUID) throws {
        let data = Data(secret.utf8)
        var attributes = baseQuery(account: ref.uuidString)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = accessibility
        var status = client.add(attributes)
        if status == errSecDuplicateItem {
            status = client.update(baseQuery(account: ref.uuidString), with: [kSecValueData as String: data])
        }
        guard status == errSecSuccess else { throw failure(status, otherwise: .secretWriteFailed, action: "save") }
    }

    func load(_ ref: UUID) throws -> String? {
        var query = baseQuery(account: ref.uuidString)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = client.copy(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw failure(status, otherwise: .secretReadFailed, action: "load") }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            Self.log.error("Keychain load returned unreadable data")
            throw StoreError.secretReadFailed
        }
        return value
    }

    func delete(_ ref: UUID) throws {
        let query = baseQuery(account: ref.uuidString)
        var status = client.delete(query)
        // An item of a build whose executable has another name is refused this way.
        if status == errSecInvalidOwnerEdit, domain == .login { status = client.deleteByReference(query) }
        if status == errSecSuccess || status == errSecItemNotFound { return }
        throw failure(status, otherwise: .secretDeleteFailed, action: "delete")
    }

    /// Reads attributes only, so it never asks the user to allow access to a secret.
    func listReferences() throws -> Set<UUID> {
        var query = serviceQuery()
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        let (status, result) = client.copy(query)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw failure(status, otherwise: .secretListFailed, action: "list")
        }
        var refs = Set<UUID>()
        for item in items {
            if let account = item[kSecAttrAccount as String] as? String, let uuid = UUID(uuidString: account) {
                refs.insert(uuid)
            }
        }
        return refs
    }

    func creationDate(of ref: UUID) throws -> Date? {
        var query = baseQuery(account: ref.uuidString)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = client.copy(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw failure(status, otherwise: .secretReadFailed, action: "attributes") }
        guard let attributes = item as? [String: Any], let date = attributes[kSecAttrCreationDate as String] as? Date else {
            Self.log.error("Keychain attributes lack a creation date")
            throw StoreError.secretReadFailed
        }
        return date
    }

    private var accessibility: CFString {
        switch domain {
        case .dataProtection: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        case .login: kSecAttrAccessibleWhenUnlocked
        }
    }

    private func serviceQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ]
        if domain == .dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query = serviceQuery()
        query[kSecAttrAccount as String] = account
        return query
    }

    private func failure(_ status: OSStatus, otherwise: StoreError, action: String) -> StoreError {
        let error = Self.error(for: status, otherwise: otherwise)
        Self.log.error("Keychain \(action, privacy: .public) failed: \(status, privacy: .public)")
        return error
    }

    /// A denied or cancelled prompt and a keychain that cannot ask are reported as `secretAccessDenied`,
    /// never as a missing item. The caller keeps the stored item untouched.
    /// errSecInvalidOwnerEdit is what a delete returns when the program that created the item has
    /// another executable name and signature.
    static func error(for status: OSStatus, otherwise: StoreError) -> StoreError {
        switch status {
        case errSecMissingEntitlement, errSecNotAvailable, errSecNoSuchKeychain, errSecNoDefaultKeychain:
            return .secretStoreUnavailable
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired,
            errSecInvalidOwnerEdit:
            return .secretAccessDenied
        default:
            return otherwise
        }
    }
}
