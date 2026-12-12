import Foundation
import SwiftData

public enum SecretInput: Sendable {
    case password(String)
    case privateKey(text: String, keyInfo: ImportedKey)

    public var kind: IdentityKind {
        switch self {
        case .password: return .password
        case .privateKey: return .key
        }
    }

    public static func importedPrivateKey(_ text: String) throws -> SecretInput {
        let keyInfo = try KeyImport.importKey(Data(text.utf8))
        return .privateKey(text: text, keyInfo: keyInfo)
    }
}

public enum SecretChange: Sendable {
    case set(SecretInput)
    case remove
}

public enum PassphraseChange: Sendable {
    case set(String)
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
    public var passphrase: PassphraseChange?

    public init(
        name: String,
        username: String = "",
        kind: IdentityKind,
        secret: SecretChange? = nil,
        passphrase: PassphraseChange? = nil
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
        try checkConsistency(kind: input.kind, secret: input.secret, passphrase: input.passphrase != nil)
        var stagedSecret: SecretReference?
        var passphraseRef: UUID?
        do {
            if let secret = input.secret {
                stagedSecret = try StoreSupport.stageSecret(secret, store: secrets)
            }
            if let passphrase = input.passphrase {
                passphraseRef = try StoreSupport.stagePassphrase(passphrase, store: secrets)
            }
        } catch {
            if let stagedSecret { try? secrets.delete(stagedSecret.ref) }
            if let passphraseRef { try? secrets.delete(passphraseRef) }
            throw error
        }
        let identities = try context.fetch(FetchDescriptor<Identity>())
        guard !identities.contains(where: { $0.id == input.id }) else {
            if let stagedSecret { try? secrets.delete(stagedSecret.ref) }
            if let passphraseRef { try? secrets.delete(passphraseRef) }
            throw StoreError.saveFailed
        }
        let keyInfo: ImportedKey?
        switch input.secret {
        case .privateKey(_, let info): keyInfo = info
        case .password, nil: keyInfo = nil
        }
        let identity = Identity(
            id: input.id,
            name: name,
            username: username,
            kind: input.kind,
            secret: stagedSecret,
            passphraseRef: passphraseRef,
            publicKeyFingerprint: keyInfo?.fingerprint,
            keyType: keyInfo?.keyType,
            sortIndex: StoreSupport.nextSortIndex(identities.map(\.sortIndex))
        )
        context.insert(identity)
        do {
            try StoreSupport.save(context)
        } catch {
            if let stagedSecret { try? secrets.delete(stagedSecret.ref) }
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
        let keptKind: IdentityKind? = {
            if case .set(let input) = edit.secret { return input.kind }
            if edit.secret == nil { return identity.secret?.kind }
            return nil
        }()
        let keepsPassphrase: Bool = {
            switch edit.passphrase {
            case .none: return identity.passphraseRef != nil
            case .set: return true
            case .remove: return false
            }
        }()
        if edit.kind != identity.kind, keptKind != nil {
            guard case .set = edit.secret else {
                throw StoreError.secretChangeRequired
            }
        }
        try checkConsistency(kind: edit.kind, secretKind: keptKind, passphrase: keepsPassphrase)
        if case .set(.privateKey) = edit.secret,
           identity.passphraseRef != nil, edit.passphrase == nil {
            throw StoreError.passphraseChangeRequired
        }
        if edit.kind == .key, keptKind == .key,
           edit.secret == nil, identity.publicKeyFingerprint == nil {
            throw StoreError.keyInfoRequired
        }
        var stagedSecret: SecretReference?
        var stagedPassphrase: UUID?
        do {
            if case .set(let input) = edit.secret {
                stagedSecret = try StoreSupport.stageSecret(input, store: secrets)
            }
            if case .set(let passphrase) = edit.passphrase {
                stagedPassphrase = try StoreSupport.stagePassphrase(passphrase, store: secrets)
            }
        } catch {
            if let stagedSecret { try? secrets.delete(stagedSecret.ref) }
            if let stagedPassphrase { try? secrets.delete(stagedPassphrase) }
            throw error
        }
        let replacedSecret = identity.secret
        let replacedPassphrase = identity.passphraseRef
        identity.name = name
        identity.username = username
        identity.kind = edit.kind
        if let stagedSecret {
            identity.secret = stagedSecret
            if case .set(.privateKey(_, let info)) = edit.secret {
                identity.publicKeyFingerprint = info.fingerprint
                identity.keyType = info.keyType
            }
        } else if case .remove = edit.secret {
            identity.secret = nil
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
            identity.secret = nil
            identity.passphraseRef = nil
        }
        do {
            try StoreSupport.save(context)
        } catch {
            if let stagedSecret { try? secrets.delete(stagedSecret.ref) }
            if let stagedPassphrase { try? secrets.delete(stagedPassphrase) }
            throw error
        }
        if stagedSecret != nil, let replacedSecret { try secrets.delete(replacedSecret.ref) }
        if stagedPassphrase != nil, let replacedPassphrase { try secrets.delete(replacedPassphrase) }
        if case .remove = edit.secret, let replacedSecret { try secrets.delete(replacedSecret.ref) }
        if case .remove = edit.passphrase, let replacedPassphrase { try secrets.delete(replacedPassphrase) }
        return IdentitySnapshot(identity)
    }

    public func delete(_ id: UUID) throws {
        let context = ModelContext(container)
        let identity = try StoreSupport.identity(in: context, id: id)
        let secret = identity.secret
        let passphraseRef = identity.passphraseRef
        context.delete(identity)
        try StoreSupport.save(context)
        if let secret { try secrets.delete(secret.ref) }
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
        guard case .password(let ref) = identity.secret else { return nil }
        guard let value = try secrets.load(ref) else { throw StoreError.secretMissing }
        return value
    }

    public func privateKey(for id: UUID) throws -> String? {
        let context = ModelContext(container)
        let identity = try StoreSupport.identity(in: context, id: id)
        guard case .privateKey(let ref) = identity.secret else { return nil }
        guard let value = try secrets.load(ref) else { throw StoreError.secretMissing }
        return value
    }

    public func passphrase(for id: UUID) throws -> String? {
        let context = ModelContext(container)
        let identity = try StoreSupport.identity(in: context, id: id)
        guard let ref = identity.passphraseRef else { return nil }
        guard let value = try secrets.load(ref) else { throw StoreError.secretMissing }
        return value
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
            if let secret = identity.secret { referenced.insert(secret.ref) }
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

    private func checkConsistency(kind: IdentityKind, secret: SecretInput?, passphrase: Bool) throws {
        try checkConsistency(kind: kind, secretKind: secret?.kind, passphrase: passphrase)
    }

    private func checkConsistency(kind: IdentityKind, secretKind: IdentityKind?, passphrase: Bool) throws {
        switch kind {
        case .password:
            guard secretKind == .password else {
                throw secretKind == nil ? StoreError.secretRequired : StoreError.secretNotAllowed
            }
            guard !passphrase else { throw StoreError.passphraseNotAllowed }
        case .key:
            guard secretKind == .key else {
                throw secretKind == nil ? StoreError.secretRequired : StoreError.secretNotAllowed
            }
        case .agent:
            guard secretKind == nil else { throw StoreError.secretNotAllowed }
            guard !passphrase else { throw StoreError.passphraseNotAllowed }
        }
    }
}
