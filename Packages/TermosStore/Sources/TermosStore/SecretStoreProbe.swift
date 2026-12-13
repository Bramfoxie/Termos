import Foundation

public enum SecretStoreAvailability: Sendable, Equatable {
    case available
    /// The keychain cannot be used by this build or on this Mac.
    case unavailable
    /// The keychain answered with an error.
    case failed
}

public enum SecretStoreProbe {
    /// Lists the store, then saves and deletes one item with a random reference.
    ///
    /// Listing alone cannot tell a build without the data protection entitlement from a working
    /// one: an empty listing succeeds and only the first save fails. The item belongs to the app,
    /// so neither call asks the user for access, and nothing stays behind unless the delete fails.
    public static func run(_ store: any SecretStore) -> SecretStoreAvailability {
        let ref = UUID()
        do {
            _ = try store.listReferences()
            try store.save("probe", ref: ref)
        } catch StoreError.secretStoreUnavailable {
            return .unavailable
        } catch {
            return .failed
        }
        do {
            try store.delete(ref)
        } catch {
            return .failed
        }
        return .available
    }
}
