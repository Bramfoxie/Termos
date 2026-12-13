import Foundation

public enum SecretStoreAvailability: Sendable, Equatable {
    case available
    /// The keychain cannot be used by this build or on this Mac.
    case unavailable
    /// The keychain answered with an error.
    case failed
}

public enum SecretStoreProbe {
    /// Lists the references of the store. Listing reads attributes only: it creates and removes no
    /// item and never asks the user to allow access to a secret.
    public static func run(_ store: any SecretStore) -> SecretStoreAvailability {
        do {
            _ = try store.listReferences()
            return .available
        } catch StoreError.secretStoreUnavailable {
            return .unavailable
        } catch {
            return .failed
        }
    }
}
