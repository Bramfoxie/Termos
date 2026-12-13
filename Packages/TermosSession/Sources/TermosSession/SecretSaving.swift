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

/// Writes typed secrets to identities after the connection that used them succeeded.
public protocol SecretSaving: Sendable {
    func save(_ secret: TypedSecret, identity: UUID) async throws
}

public struct StoreSecretSaver: SecretSaving {
    let identities: any IdentityRepository

    public init(identities: any IdentityRepository) {
        self.identities = identities
    }

    public func save(_ secret: TypedSecret, identity id: UUID) async throws {
        let identity = try await identities.get(id)
        let edit: IdentityEdit
        switch secret {
        case .password(let value):
            guard identity.kind == .password else { return }
            edit = IdentityEdit(
                name: identity.name, username: identity.username, kind: .password,
                secret: .set(.password(value)))
        case .passphrase(let value):
            guard identity.kind == .key, identity.hasSecret else { return }
            edit = IdentityEdit(
                name: identity.name, username: identity.username, kind: .key, passphrase: .set(value))
        }
        _ = try await identities.update(id, edit)
    }
}
