import Foundation
import SwiftData

/// What an `Identity` row holds. Since schema version 4 every row is a key; password and agent
/// rows exist only until `CredentialMigration` has moved them to their hosts.
public enum IdentityKind: Int, Codable, Sendable, CaseIterable {
    case password = 0
    case key = 1
    case agent = 2
}

public enum SecretReference: Sendable, Equatable, Hashable {
    case password(UUID)
    case privateKey(UUID)

    public var ref: UUID {
        switch self {
        case .password(let ref), .privateKey(let ref): return ref
        }
    }

    public var kind: IdentityKind {
        switch self {
        case .password: return .password
        case .privateKey: return .key
        }
    }

    public var storage: String {
        switch self {
        case .password(let ref): return "password:\(ref.uuidString)"
        case .privateKey(let ref): return "privateKey:\(ref.uuidString)"
        }
    }

    public init?(storage: String) {
        let parts = storage.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, let ref = UUID(uuidString: parts[1]) else { return nil }
        switch parts[0] {
        case "password": self = .password(ref)
        case "privateKey": self = .privateKey(ref)
        default: return nil
        }
    }
}

/// A shared SSH key. The entity keeps the name of schema version 3, whose identities could also
/// hold a password or stand for the SSH agent; `username` is read only by the migration.
@Model
public final class Identity {
    @Attribute(.unique) public var id: UUID = UUID()
    public var name: String = ""
    public var username: String = ""
    public var kindRaw: Int = IdentityKind.password.rawValue
    public var secretStorage: String? = nil
    public var passphraseRef: UUID? = nil
    public var publicKeyFingerprint: String? = nil
    public var keyType: String? = nil
    public var sortIndex: Int = 0
    public var createdAt: Date = Date()

    @Relationship(deleteRule: .nullify, inverse: \Host.identity)
    public var hosts: [Host] = []

    public init(
        id: UUID = UUID(),
        name: String = "",
        username: String = "",
        kind: IdentityKind = .password,
        secret: SecretReference? = nil,
        passphraseRef: UUID? = nil,
        publicKeyFingerprint: String? = nil,
        keyType: String? = nil,
        sortIndex: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.username = username
        self.kindRaw = kind.rawValue
        self.secretStorage = secret?.storage
        self.passphraseRef = passphraseRef
        self.publicKeyFingerprint = publicKeyFingerprint
        self.keyType = keyType
        self.sortIndex = sortIndex
        self.createdAt = createdAt
    }

    public var kind: IdentityKind {
        get { IdentityKind(rawValue: kindRaw) ?? .password }
        set { kindRaw = newValue.rawValue }
    }

    public var secret: SecretReference? {
        get { secretStorage.flatMap(SecretReference.init(storage:)) }
        set { secretStorage = newValue?.storage }
    }
}

public struct KeySnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    /// False for a key restored from a backup without secrets.
    public let hasPrivateKey: Bool
    public let hasPassphrase: Bool
    public let publicKeyFingerprint: String?
    public let keyType: String?
    public let sortIndex: Int
    public let createdAt: Date

    public init(
        id: UUID,
        name: String,
        hasPrivateKey: Bool,
        hasPassphrase: Bool,
        publicKeyFingerprint: String?,
        keyType: String?,
        sortIndex: Int,
        createdAt: Date
    ) {
        self.id = id
        self.name = name
        self.hasPrivateKey = hasPrivateKey
        self.hasPassphrase = hasPassphrase
        self.publicKeyFingerprint = publicKeyFingerprint
        self.keyType = keyType
        self.sortIndex = sortIndex
        self.createdAt = createdAt
    }

    public init(_ key: Identity) {
        self.init(
            id: key.id,
            name: key.name,
            hasPrivateKey: key.secret != nil,
            hasPassphrase: key.passphraseRef != nil,
            publicKeyFingerprint: key.publicKeyFingerprint,
            keyType: key.keyType,
            sortIndex: key.sortIndex,
            createdAt: key.createdAt
        )
    }
}

/// The private key text and passphrase of a key.
public struct KeySecrets: Codable, Sendable, Equatable {
    public let privateKey: String
    public let passphrase: String?

    public init(privateKey: String, passphrase: String?) {
        self.privateKey = privateKey
        self.passphrase = passphrase
    }
}

extension KeySecrets: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "KeySecrets(privateKey: <redacted>, passphrase: \(passphrase == nil ? "nil" : "<redacted>"))"
    }

    public var debugDescription: String { description }
}
