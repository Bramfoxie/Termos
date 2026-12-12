import Foundation
import os
import Security
import TermosCore

public struct KeychainSecretStore: SecretStore {
    private let service: String

    public init(service: String) {
        self.service = service
    }

    private static var log: Logger { AppLog(category: .store).logger }

    @discardableResult
    public func save(_ secret: String, ref: UUID) throws -> UUID {
        let data = Data(secret.utf8)
        var attributes = baseQuery(account: ref.uuidString)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(
                baseQuery(account: ref.uuidString) as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )
        }
        if status == errSecMissingEntitlement { throw StoreError.secretStoreUnavailable }
        guard status == errSecSuccess else {
            Self.log.error("Keychain save failed: \(status, privacy: .public)")
            throw StoreError.secretWriteFailed
        }
        return ref
    }

    public func load(_ ref: UUID) throws -> String? {
        var query = baseQuery(account: ref.uuidString)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        if status == errSecMissingEntitlement { throw StoreError.secretStoreUnavailable }
        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            Self.log.error("Keychain load failed: \(status, privacy: .public)")
            throw StoreError.secretReadFailed
        }
        return value
    }

    public func delete(_ ref: UUID) throws {
        let status = SecItemDelete(baseQuery(account: ref.uuidString) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound { return }
        if status == errSecMissingEntitlement { throw StoreError.secretStoreUnavailable }
        Self.log.error("Keychain delete failed: \(status, privacy: .public)")
        throw StoreError.secretDeleteFailed
    }

    public func listReferences() throws -> Set<UUID> {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        if status == errSecMissingEntitlement { throw StoreError.secretStoreUnavailable }
        guard status == errSecSuccess,
              let items = result as? [[String: Any]] else {
            Self.log.error("Keychain list failed: \(status, privacy: .public)")
            throw StoreError.secretListFailed
        }
        var refs = Set<UUID>()
        for item in items {
            if let account = item[kSecAttrAccount as String] as? String,
               let uuid = UUID(uuidString: account) {
                refs.insert(uuid)
            }
        }
        return refs
    }

    public func creationDate(of ref: UUID) throws -> Date? {
        var query = baseQuery(account: ref.uuidString)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        if status == errSecMissingEntitlement { throw StoreError.secretStoreUnavailable }
        guard status == errSecSuccess,
              let attributes = item as? [String: Any],
              let date = attributes[kSecAttrCreationDate as String] as? Date else {
            Self.log.error("Keychain attribute read failed: \(status, privacy: .public)")
            throw StoreError.secretReadFailed
        }
        return date
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}
