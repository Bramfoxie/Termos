import Foundation
import Security

/// The four SecItem calls the keychain stores use, so tests can replace the system.
protocol KeychainClient: Sendable {
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], with attributes: [String: Any]) -> OSStatus
    func copy(_ query: [String: Any]) -> (status: OSStatus, result: Any?)
    func delete(_ query: [String: Any]) -> OSStatus
    /// Looks the item up and deletes it through its reference, which the login keychain allows
    /// where `delete` answers `errSecInvalidOwnerEdit`.
    func deleteByReference(_ query: [String: Any]) -> OSStatus
}

struct SystemKeychainClient: KeychainClient {
    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func update(_ query: [String: Any], with attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func copy(_ query: [String: Any]) -> (status: OSStatus, result: Any?) {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return (status, item)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }

    // The attribute silences the warning for the file keychain call, which has no replacement.
    @available(macOS, deprecated: 10.10)
    func deleteByReference(_ query: [String: Any]) -> OSStatus {
        var lookup = query
        lookup[kSecReturnRef as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        guard status == errSecSuccess, let item, CFGetTypeID(item) == SecKeychainItemGetTypeID() else {
            return status == errSecSuccess ? errSecInvalidItemRef : status
        }
        return SecKeychainItemDelete(unsafeDowncast(item, to: SecKeychainItem.self))
    }
}
