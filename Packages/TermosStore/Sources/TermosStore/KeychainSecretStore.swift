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
        var lastStatus: OSStatus = errSecSuccess
        for dataProtection in [true, false] {
            var attributes = baseQuery(account: ref.uuidString, dataProtection: dataProtection)
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            var status = SecItemAdd(attributes as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(
                    baseQuery(account: ref.uuidString, dataProtection: dataProtection) as CFDictionary,
                    [kSecValueData as String: data] as CFDictionary
                )
            }
            if status == errSecSuccess {
                for other in [true, false] where other != dataProtection {
                    SecItemDelete(baseQuery(account: ref.uuidString, dataProtection: other) as CFDictionary)
                }
                return ref
            }
            lastStatus = status
        }
        Self.log.error("Keychain save failed: \(lastStatus, privacy: .public)")
        throw StoreError.secretWriteFailed
    }

    public func load(_ ref: UUID) -> String? {
        for dataProtection in [true, false] {
            var query = baseQuery(account: ref.uuidString, dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecSuccess,
               let data = item as? Data,
               let value = String(data: data, encoding: .utf8) {
                return value
            }
        }
        return nil
    }

    public func delete(_ ref: UUID) {
        for dataProtection in [true, false] {
            SecItemDelete(baseQuery(account: ref.uuidString, dataProtection: dataProtection) as CFDictionary)
        }
    }

    public func listReferences() throws -> Set<UUID> {
        var refs = Set<UUID>()
        for dataProtection in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrSynchronizable as String: false,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecReturnAttributes as String: true,
            ]
            if dataProtection {
                query[kSecUseDataProtectionKeychain as String] = true
            }
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { continue }
            guard status == errSecSuccess,
                  let items = result as? [[String: Any]] else {
                Self.log.error("Keychain list failed: \(status, privacy: .public)")
                throw StoreError.secretListFailed
            }
            for item in items {
                if let account = item[kSecAttrAccount as String] as? String,
                   let uuid = UUID(uuidString: account) {
                    refs.insert(uuid)
                }
            }
        }
        return refs
    }

    private func baseQuery(account: String, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }
}
