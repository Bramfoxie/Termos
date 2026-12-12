import Foundation
import SwiftData

public struct SecretInput: Sendable {
    public var value: String
    public var keyInfo: ImportedKey?

    public init(value: String, keyInfo: ImportedKey? = nil) {
        self.value = value
        self.keyInfo = keyInfo
    }
}

public enum SecretChange: Sendable {
    case set(SecretInput)
    case remove
}

public struct NewIdentity: Sendable {
    public var id: UUID
    public var name: String
    public var username: String
    public var kind: IdentityKind
    public var secret: SecretInput?
    public var passphrase: String?

    public init(
        id: UUID = UUID(),
        name: String,
        username: String = "",
        kind: IdentityKind,
        secret: SecretInput? = nil,
        passphrase: String? = nil
    ) {
        self.id = id
        self.name = name
        self.username = username
        self.kind = kind
        self.secret = secret
        self.passphrase = passphrase
    }
}

public struct IdentityEdit: Sendable {
    public var name: String
    public var username: String
    public var kind: IdentityKind
    public var secret: SecretChange?
    public var passphrase: SecretChange?

    public init(
        name: String,
        username: String = "",
        kind: IdentityKind,
        secret: SecretChange? = nil,
        passphrase: SecretChange? = nil
    ) {
        self.name = name
        self.username = username
        self.kind = kind
        self.secret = secret
        self.passphrase = passphrase
    }
}

public protocol IdentityRepository: Sendable {
    @StoreActor func list() throws -> [IdentitySnapshot]
    @StoreActor func get(_ id: UUID) throws -> IdentitySnapshot
    @StoreActor func create(_ input: NewIdentity) throws -> IdentitySnapshot
    @StoreActor func update(_ id: UUID, _ edit: IdentityEdit) throws -> IdentitySnapshot
    @StoreActor func delete(_ id: UUID) throws
    @StoreActor func reorder(_ ids: [UUID]) throws -> [IdentitySnapshot]
    @StoreActor func credentials(for id: UUID) throws -> IdentityCredentials
    @StoreActor func password(for id: UUID) throws -> String?
    @StoreActor func privateKey(for id: UUID) throws -> String?
    @StoreActor func passphrase(for id: UUID) throws -> String?
    @StoreActor func reconcileOrphanSecrets() throws -> Int
}

public struct LiveIdentityRepository: IdentityRepository {
    private let container: ModelContainer
    private let secrets: any SecretStore

    public init(container: ModelContainer, secretStore: any SecretStore) {
        self.container = container
        self.secrets = secretStore
    }

    public func list() throws -> [IdentitySnapshot] {
        let context = ModelContext(container)
        let identities = try context.fetch(FetchDescriptor<Identity>())
        return identities
            .sorted { ($0.sortIndex, $0.createdAt, $0.id.uuidString) < ($1.sortIndex, $1.createdAt, $1.id.uuidString) }
            .map(IdentitySnapshot.init)
    }

    public func get(_ id: UUID) throws -> IdentitySnapshot {
        let context = ModelContext(container)
        return IdentitySnapshot(try StoreSupport.identity(in: context, id: id))
    }

    public func create(_ input: NewIdentity) throws -> IdentitySnapshot {
        let context = ModelContext(container)
        let name = try StoreValidation.label(input.name)
        let username = try StoreValidation.username(input.username)
        try checkConsistency(kind: input.kind, secret: input.secret != nil, passphrase: input.passphrase != nil)
        if input.kind == .key, input.secret != nil, input.secret?.keyInfo == nil {
            throw StoreError.keyInfoRequired
        }
        var secretRef: UUID?
        var passphraseRef: UUID?
        do {
            if let secret = input.secret {
                secretRef = try StoreSupport.stageSecret(secret.value, store: secrets)
            }
            if let passphrase = input.passphrase {
                passphraseRef = try StoreSupport.stageSecret(passphrase, store: secrets)
            }
        } catch {
            if let secretRef { try? secrets.delete(secretRef) }
            if let passphraseRef { try? secrets.delete(passphraseRef) }
            throw error
        }
        let identities = try context.fetch(FetchDescriptor<Identity>())
        guard !identities.contains(where: { $0.id == input.id }) else {
            if let secretRef { try? secrets.delete(secretRef) }
            if let passphraseRef { try? secrets.delete(passphraseRef) }
            throw StoreError.saveFailed
        }
        let identity = Identity(
            id: input.id,
            name: name,
            username: username,
            kind: input.kind,
            secretRef: secretRef,
            passphraseRef: passphraseRef,
            publicKeyFingerprint: input.secret?.keyInfo?.fingerprint,
            keyType: input.secret?.keyInfo?.keyType,
            sortIndex: StoreSupport.nextSortIndex(identities.map(\.sortIndex))
        )
        context.insert(identity)
        do {
            try StoreSupport.save(context)
        } catch {
            if let secretRef { try? secrets.delete(secretRef) }
            if let passphraseRef { try? secrets.delete(passphraseRef) }
            throw error
        }
        return IdentitySnapshot(identity)
    }

    public func update(_ id: UUID, _ edit: IdentityEdit) throws -> IdentitySnapshot {
        let context = ModelContext(container)
        let identity = try StoreSupport.identity(in: context, id: id)
        let name = try StoreValidation.label(edit.name)
        let username = try StoreValidation.username(edit.username)
        let keepsSecret: Bool = {
            switch edit.secret {
            case .none: return identity.secretRef != nil
            case .set: return true
            case .remove: return false
            }
        }()
        let keepsPassphrase: Bool = {
            switch edit.passphrase {
            case .none: return identity.passphraseRef != nil
            case .set: return true
            case .remove: return false
            }
        }()
        try checkConsistency(kind: edit.kind, secret: keepsSecret, passphrase: keepsPassphrase)
        if edit.kind == .key {
            let needsKeyInfo: Bool = {
                if case .set = edit.secret { return true }
                if edit.secret == nil, identity.publicKeyFingerprint == nil { return true }
                return false
            }()
            if needsKeyInfo {
                guard case .set(let input) = edit.secret, input.keyInfo != nil else {
                    throw StoreError.keyInfoRequired
                }
            }
        }
        var stagedSecret: UUID?
        var stagedPassphrase: UUID?
        do {
            if case .set(let input) = edit.secret {
                stagedSecret = try StoreSupport.stageSecret(input.value, store: secrets)
            }
            if case .set(let input) = edit.passphrase {
                stagedPassphrase = try StoreSupport.stageSecret(input.value, store: secrets)
            }
        } catch {
            if let stagedSecret { try? secrets.delete(stagedSecret) }
            if let stagedPassphrase { try? secrets.delete(stagedPassphrase) }
            throw error
        }
        let replacedSecret = identity.secretRef
        let replacedPassphrase = identity.passphraseRef
        identity.name = name
        identity.username = username
        identity.kind = edit.kind
        if let stagedSecret {
            identity.secretRef = stagedSecret
            if case .set(let input) = edit.secret {
                identity.publicKeyFingerprint = input.keyInfo?.fingerprint
                identity.keyType = input.keyInfo?.keyType
            }
        } else if case .remove = edit.secret {
            identity.secretRef = nil
            identity.publicKeyFingerprint = nil
            identity.keyType = nil
        }
        if let stagedPassphrase {
            identity.passphraseRef = stagedPassphrase
        } else if case .remove = edit.passphrase {
            identity.passphraseRef = nil
        }
        if edit.kind != .key {
            identity.publicKeyFingerprint = nil
            identity.keyType = nil
        }
        if edit.kind == .agent {
            identity.secretRef = nil
            identity.passphraseRef = nil
        }
        do {
            try StoreSupport.save(context)
        } catch {
            if let stagedSecret { try? secrets.delete(stagedSecret) }
            if let stagedPassphrase { try? secrets.delete(stagedPassphrase) }
            throw error
        }
        if stagedSecret != nil, let replacedSecret { try secrets.delete(replacedSecret) }
        if stagedPassphrase != nil, let replacedPassphrase { try secrets.delete(replacedPassphrase) }
        if case .remove = edit.secret, let replacedSecret { try secrets.delete(replacedSecret) }
        if case .remove = edit.passphrase, let replacedPassphrase { try secrets.delete(replacedPassphrase) }
        return IdentitySnapshot(identity)
    }

    public func delete(_ id: UUID) throws {
        let context = ModelContext(container)
        let identity = try StoreSupport.identity(in: context, id: id)
        let secretRef = identity.secretRef
        let passphraseRef = identity.passphraseRef
        context.delete(identity)
        try StoreSupport.save(context)
        if let secretRef { try secrets.delete(secretRef) }
        if let passphraseRef { try secrets.delete(passphraseRef) }
    }

    public func reorder(_ ids: [UUID]) throws -> [IdentitySnapshot] {
        let context = ModelContext(container)
        let identities = try context.fetch(FetchDescriptor<Identity>())
        try StoreSupport.reorder(identities, ids: ids, idOf: \.id, setIndex: { $0.sortIndex = $1 })
        try StoreSupport.save(context)
        return try list()
    }

    public func credentials(for id: UUID) throws -> IdentityCredentials {
        let context = ModelContext(container)
        let identity = try StoreSupport.identity(in: context, id: id)
        return try StoreSupport.credentials(for: identity, store: secrets)
    }

    public func password(for id: UUID) throws -> String? {
        let context = ModelContext(container)
        let identity = try StoreSupport.identity(in: context, id: id)
        guard let ref = identity.secretRef, identity.kind == .password else { return nil }
        return try secrets.load(ref)
    }

    public func privateKey(for id: UUID) throws -> String? {
        let context = ModelContext(container)
        let identity = try StoreSupport.identity(in: context, id: id)
        guard let ref = identity.secretRef, identity.kind == .key else { return nil }
        return try secrets.load(ref)
    }

    public func passphrase(for id: UUID) throws -> String? {
        let context = ModelContext(container)
        let identity = try StoreSupport.identity(in: context, id: id)
        guard let ref = identity.passphraseRef else { return nil }
        return try secrets.load(ref)
    }

    public func reconcileOrphanSecrets() throws -> Int {
        let context = ModelContext(container)
        let identities: [Identity]
        do {
            identities = try context.fetch(FetchDescriptor<Identity>())
        } catch {
            throw StoreError.saveFailed
        }
        var referenced = Set<UUID>()
        for identity in identities {
            if let ref = identity.secretRef { referenced.insert(ref) }
            if let ref = identity.passphraseRef { referenced.insert(ref) }
        }
        let stored: Set<UUID>
        do {
            stored = try secrets.listReferences()
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.secretListFailed
        }
        var removed = 0
        for ref in stored.subtracting(referenced) {
            try secrets.delete(ref)
            removed += 1
        }
        return removed
    }

    private func checkConsistency(kind: IdentityKind, secret: Bool, passphrase: Bool) throws {
        switch kind {
        case .password:
            guard secret else { throw StoreError.secretRequired }
            guard !passphrase else { throw StoreError.passphraseNotAllowed }
        case .key:
            guard secret else { throw StoreError.secretRequired }
        case .agent:
            guard !secret else { throw StoreError.secretNotAllowed }
            guard !passphrase else { throw StoreError.passphraseNotAllowed }
        }
    }
}
