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

    public static func importedPrivateKey(
        _ text: String,
        timeout: TimeInterval = KeyImport.importTimeout
    ) async throws -> SecretInput {
        let keyInfo = try await KeyImport.importKey(Data(text.utf8), timeout: timeout)
        return .privateKey(text: text, keyInfo: keyInfo)
    }
}

extension SecretInput: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        switch self {
        case .password: return "password(<redacted>)"
        case .privateKey(_, let info): return "privateKey(<redacted>, \(info.keyType) \(info.fingerprint))"
        }
    }

    public var debugDescription: String { description }
}

public enum SecretChange: Sendable {
    case set(SecretInput)
    case remove
}

extension SecretChange: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        switch self {
        case .set(let input): return "set(\(input))"
        case .remove: return "remove"
        }
    }

    public var debugDescription: String { description }
}

public enum PassphraseChange: Sendable {
    case set(String)
    case remove
}

extension PassphraseChange: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        switch self {
        case .set: return "set(<redacted>)"
        case .remove: return "remove"
        }
    }

    public var debugDescription: String { description }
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
    @StoreActor func reconcileOrphanSecrets(gracePeriod: TimeInterval) throws -> Int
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
        let identities = try context.fetch(FetchDescriptor<Identity>())
        guard !identities.contains(where: { $0.id == input.id }) else {
            throw StoreError.saveFailed
        }
        let (stagedSecret, stagedPassphrase) = try stageNewSecrets(
            secret: input.secret, passphrase: input.passphrase, in: context)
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
            passphraseRef: stagedPassphrase,
            publicKeyFingerprint: keyInfo?.fingerprint,
            keyType: keyInfo?.keyType,
            sortIndex: StoreSupport.nextSortIndex(identities.map(\.sortIndex))
        )
        context.insert(identity)
        if let stagedSecret { try StoreSupport.removeLedger([stagedSecret.ref], in: context) }
        if let stagedPassphrase { try StoreSupport.removeLedger([stagedPassphrase], in: context) }
        do {
            try StoreSupport.save(context)
        } catch {
            discard(stagedSecret: stagedSecret, stagedPassphrase: stagedPassphrase, in: context)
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
        let setSecret: SecretInput? = {
            if case .set(let input) = edit.secret { return input }
            return nil
        }()
        let setPassphrase: String? = {
            if case .set(let passphrase) = edit.passphrase { return passphrase }
            return nil
        }()
        let (stagedSecret, stagedPassphrase) = try stageNewSecrets(
            secret: setSecret, passphrase: setPassphrase, in: context)
        let stagedRefs = [stagedSecret?.ref, stagedPassphrase].compactMap { $0 }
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
        var retired: [UUID] = []
        if stagedSecret != nil, let replacedSecret { retired.append(replacedSecret.ref) }
        if stagedPassphrase != nil, let replacedPassphrase { retired.append(replacedPassphrase) }
        if case .remove = edit.secret, let replacedSecret { retired.append(replacedSecret.ref) }
        if case .remove = edit.passphrase, let replacedPassphrase { retired.append(replacedPassphrase) }
        if !retired.isEmpty {
            StoreSupport.insertLedger(retired, state: .retired, in: context)
        }
        try StoreSupport.removeLedger(stagedRefs, in: context)
        do {
            try StoreSupport.save(context)
        } catch {
            discard(stagedSecret: stagedSecret, stagedPassphrase: stagedPassphrase, in: context)
            throw error
        }
        do {
            for ref in retired {
                try secrets.delete(ref)
            }
        } catch {
            if let error = error as? StoreError { throw error }
            throw StoreError.secretDeleteFailed
        }
        try StoreSupport.removeLedger(retired, in: context)
        try StoreSupport.save(context)
        return IdentitySnapshot(identity)
    }

    public func delete(_ id: UUID) throws {
        let context = ModelContext(container)
        let identity = try StoreSupport.identity(in: context, id: id)
        let retired = [identity.secret?.ref, identity.passphraseRef].compactMap { $0 }
        if !retired.isEmpty {
            StoreSupport.insertLedger(retired, state: .retired, in: context)
        }
        context.delete(identity)
        try StoreSupport.save(context)
        do {
            for ref in retired {
                try secrets.delete(ref)
            }
        } catch {
            if let error = error as? StoreError { throw error }
            throw StoreError.secretDeleteFailed
        }
        try StoreSupport.removeLedger(retired, in: context)
        try StoreSupport.save(context)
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
        try reconcileOrphanSecrets(gracePeriod: 900)
    }

    // gracePeriod is seconds an unreferenced secret must have existed
    // before removal, so a concurrent saver still staging its reference
    // never loses it to recovery.
    public func reconcileOrphanSecrets(gracePeriod: TimeInterval) throws -> Int {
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
        let rows = try StoreSupport.ledgerEntries(in: context)
        let stored: Set<UUID>
        do {
            stored = try secrets.listReferences()
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.secretListFailed
        }
        let now = Date()
        var removed = 0
        func resolved(_ ref: UUID, createdAt: Date?) throws -> Bool {
            guard !referenced.contains(ref) else { return false }
            guard let createdAt, now.timeIntervalSince(createdAt) > gracePeriod else { return false }
            if stored.contains(ref) {
                try secrets.delete(ref)
                removed += 1
            }
            return true
        }
        var dirty = false
        for row in rows {
            if try resolved(row.ref, createdAt: row.createdAt) {
                context.delete(row)
                dirty = true
            }
        }
        for ref in stored where !rows.contains(where: { $0.ref == ref }) {
            _ = try resolved(ref, createdAt: try secrets.creationDate(of: ref))
        }
        if dirty {
            try StoreSupport.save(context)
        }
        return removed
    }

    @StoreActor
    private func stageNewSecrets(
        secret: SecretInput?,
        passphrase: String?,
        in context: ModelContext
    ) throws -> (SecretReference?, UUID?) {
        var secretRef: SecretReference?
        switch secret {
        case .password: secretRef = .password(UUID())
        case .privateKey: secretRef = .privateKey(UUID())
        case nil: break
        }
        let passphraseRef: UUID? = passphrase == nil ? nil : UUID()
        let refs = [secretRef?.ref, passphraseRef].compactMap { $0 }
        if !refs.isEmpty {
            StoreSupport.insertLedger(refs, state: .staged, in: context)
            do {
                try StoreSupport.save(context)
            } catch {
                throw StoreError.saveFailed
            }
        }
        do {
            switch (secret, secretRef) {
            case (.password(let value), .password(let ref)):
                try secrets.save(value, ref: ref)
            case (.privateKey(let text, _), .privateKey(let ref)):
                try secrets.save(text, ref: ref)
            case (nil, nil):
                break
            default:
                throw StoreError.secretNotAllowed
            }
            if let passphrase, let passphraseRef {
                try secrets.save(passphrase, ref: passphraseRef)
            }
        } catch {
            discard(stagedSecret: secretRef, stagedPassphrase: passphraseRef, in: context)
            if let error = error as? StoreError { throw error }
            throw StoreError.secretWriteFailed
        }
        return (secretRef, passphraseRef)
    }

    @StoreActor
    private func discard(stagedSecret: SecretReference?, stagedPassphrase: UUID?, in context: ModelContext) {
        let refs = [stagedSecret?.ref, stagedPassphrase].compactMap { $0 }
        for ref in refs {
            try? secrets.delete(ref)
        }
        try? StoreSupport.removeLedger(refs, in: context)
        try? StoreSupport.save(context)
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

extension NewIdentity: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "NewIdentity(name: \(name), username: \(username), kind: \(kind), secret: \(secretDescription), passphrase: \(passphrase == nil ? "nil" : "<redacted>"))"
    }

    public var debugDescription: String { description }

    private var secretDescription: String {
        guard let secret else { return "nil" }
        return String(describing: secret)
    }
}

extension IdentityEdit: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "IdentityEdit(name: \(name), username: \(username), kind: \(kind), secret: \(secretDescription), passphrase: \(passphraseDescription))"
    }

    public var debugDescription: String { description }

    private var secretDescription: String {
        guard let secret else { return "nil" }
        return String(describing: secret)
    }

    private var passphraseDescription: String {
        guard let passphrase else { return "nil" }
        return String(describing: passphrase)
    }
}
