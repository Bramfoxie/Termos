import Foundation
import TermosStore

/// A secret the user typed into a prompt and asked to keep.
public enum TypedSecret: Sendable, Equatable {
    case password(String)
    case passphrase(String)
}

extension TypedSecret: CustomStringConvertible {
    public var description: String {
        switch self {
        case .password: "password(<redacted>)"
        case .passphrase: "passphrase(<redacted>)"
        }
    }
}

/// The record a typed secret is saved to.
public enum SecretOwner: Sendable, Equatable, Hashable {
    /// The password of a host.
    case host(UUID)
    /// The passphrase of a shared key.
    case key(UUID)
}

/// Writes typed secrets after the connection that used them succeeded.
public protocol SecretSaving: Sendable {
    func save(_ secret: TypedSecret, to owner: SecretOwner) async throws
}

public struct StoreSecretSaver: SecretSaving {
    let hosts: any HostRepository
    let keys: any KeyRepository

    public init(hosts: any HostRepository, keys: any KeyRepository) {
        self.hosts = hosts
        self.keys = keys
    }

    public func save(_ secret: TypedSecret, to owner: SecretOwner) async throws {
        switch (secret, owner) {
        case (.password(let value), .host(let id)):
            try await savePassword(value, host: id)
        case (.passphrase(let value), .key(let id)):
            let key = try await keys.get(id)
            guard key.hasPrivateKey else { return }
            _ = try await keys.update(id, KeyEdit(name: key.name, passphrase: .set(value)))
        default:
            return
        }
    }

    /// Reads the host and writes the password in one turn of the store, so no other edit falls
    /// between. A host that no longer logs in with a password keeps nothing.
    @StoreActor
    private func savePassword(_ value: String, host id: UUID) throws {
        var edit = HostEdit(try hosts.get(id))
        guard edit.authMethod == .password else { return }
        edit.password = .set(value)
        _ = try hosts.update(id, edit)
    }
}
