import Foundation
import SwiftData

public enum IdentityKind: Int, Codable, Sendable, CaseIterable {
    case password = 0
    case key = 1
    case agent = 2
}

@Model
public final class Identity {
    @Attribute(.unique) public var id: UUID = UUID()
    public var name: String = ""
    public var username: String = ""
    public var kindRaw: Int = IdentityKind.password.rawValue
    public var secretRef: UUID? = nil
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
        secretRef: UUID? = nil,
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
        self.secretRef = secretRef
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
}

public struct IdentitySnapshot: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let username: String
    public let kind: IdentityKind
    public let hasSecret: Bool
    public let hasPassphrase: Bool
    public let publicKeyFingerprint: String?
    public let keyType: String?
    public let sortIndex: Int
    public let createdAt: Date

    public init(
        id: UUID,
        name: String,
        username: String,
        kind: IdentityKind,
        hasSecret: Bool,
        hasPassphrase: Bool,
        publicKeyFingerprint: String?,
        keyType: String?,
        sortIndex: Int,
        createdAt: Date
    ) {
        self.id = id
        self.name = name
        self.username = username
        self.kind = kind
        self.hasSecret = hasSecret
        self.hasPassphrase = hasPassphrase
        self.publicKeyFingerprint = publicKeyFingerprint
        self.keyType = keyType
        self.sortIndex = sortIndex
        self.createdAt = createdAt
    }

    public init(_ identity: Identity) {
        self.init(
            id: identity.id,
            name: identity.name,
            username: identity.username,
            kind: identity.kind,
            hasSecret: identity.secretRef != nil,
            hasPassphrase: identity.passphraseRef != nil,
            publicKeyFingerprint: identity.publicKeyFingerprint,
            keyType: identity.keyType,
            sortIndex: identity.sortIndex,
            createdAt: identity.createdAt
        )
    }
}

public struct IdentityCredentials: Sendable, Equatable {
    public let username: String
    public let password: String?
    public let privateKey: String?
    public let passphrase: String?

    public init(username: String, password: String?, privateKey: String?, passphrase: String?) {
        self.username = username
        self.password = password
        self.privateKey = privateKey
        self.passphrase = passphrase
    }
}
