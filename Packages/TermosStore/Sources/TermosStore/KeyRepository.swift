import Foundation
import SwiftData

/// A private key checked by `KeyImport`, with the text that is stored.
public struct PrivateKeyInput: Sendable {
    public let text: String
    public let keyInfo: ImportedKey

    public init(text: String, keyInfo: ImportedKey) {
        self.text = text
        self.keyInfo = keyInfo
    }

    public static func imported(_ text: String, timeout: TimeInterval = KeyImport.importTimeout) async throws -> PrivateKeyInput {
        let keyInfo = try await KeyImport.importKey(Data(text.utf8), timeout: timeout)
        return PrivateKeyInput(text: text, keyInfo: keyInfo)
    }
}

extension PrivateKeyInput: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "PrivateKeyInput(<redacted>, \(keyInfo.keyType) \(keyInfo.fingerprint))" }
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

public struct NewKey: Sendable {
    public var id: UUID
    public var name: String
    public var privateKey: PrivateKeyInput
    public var passphrase: String?

    public init(id: UUID = UUID(), name: String, privateKey: PrivateKeyInput, passphrase: String? = nil) {
        self.id = id
        self.name = name
        self.privateKey = privateKey
        self.passphrase = passphrase
    }
}

public struct KeyEdit: Sendable {
    public var name: String
    /// A replacement key. A replaced key never keeps the passphrase of the old one, so `passphrase`
    /// must then be set or removed explicitly.
    public var privateKey: PrivateKeyInput?
    public var passphrase: PassphraseChange?

    public init(name: String, privateKey: PrivateKeyInput? = nil, passphrase: PassphraseChange? = nil) {
        self.name = name
        self.privateKey = privateKey
        self.passphrase = passphrase
    }
}

/// Shared SSH keys. Several hosts may log in with one key.
public protocol KeyRepository: Sendable {
    @StoreActor func list() throws -> [KeySnapshot]
    @StoreActor func get(_ id: UUID) throws -> KeySnapshot
    @StoreActor func create(_ input: NewKey) throws -> KeySnapshot
    @StoreActor func update(_ id: UUID, _ edit: KeyEdit) throws -> KeySnapshot
    /// Deletes the key and its secrets. Hosts that used it are set to `.ask`.
    @StoreActor func delete(_ id: UUID) throws
    @StoreActor func reorder(_ ids: [UUID]) throws -> [KeySnapshot]
    @StoreActor func secrets(for id: UUID) throws -> KeySecrets?
    @StoreActor func privateKey(for id: UUID) throws -> String?
    @StoreActor func passphrase(for id: UUID) throws -> String?
    @StoreActor func reconcileOrphanSecrets() throws -> Int
    @StoreActor func reconcileOrphanSecrets(gracePeriod: TimeInterval) throws -> Int
}

public struct LiveKeyRepository: KeyRepository {
    private let container: ModelContainer
    private let secrets: any SecretStore

    public init(container: ModelContainer, secretStore: any SecretStore) {
        self.container = container
        self.secrets = secretStore
    }

    public func list() throws -> [KeySnapshot] {
        let context = ModelContext(container)
        return try Self.keys(in: context)
            .sorted { ($0.sortIndex, $0.createdAt, $0.id.uuidString) < ($1.sortIndex, $1.createdAt, $1.id.uuidString) }
            .map(KeySnapshot.init)
    }

    public func get(_ id: UUID) throws -> KeySnapshot {
        KeySnapshot(try StoreSupport.key(in: ModelContext(container), id: id))
    }

    public func create(_ input: NewKey) throws -> KeySnapshot {
        let context = ModelContext(container)
        let name = try StoreValidation.label(input.name)
        let all = try context.fetch(FetchDescriptor<Identity>())
        guard !all.contains(where: { $0.id == input.id }) else { throw StoreError.saveFailed }
        let keyRef = try StoreSupport.stageSecret(input.privateKey.text, store: secrets, in: context)
        var passphraseRef: UUID?
        if let passphrase = input.passphrase {
            do {
                passphraseRef = try StoreSupport.stageSecret(passphrase, store: secrets, in: context)
            } catch {
                StoreSupport.discardStaged([keyRef], store: secrets, in: context)
                throw error
            }
        }
        let staged = [keyRef] + [passphraseRef].compactMap { $0 }
        let key = Identity(
            id: input.id,
            name: name,
            kind: .key,
            secret: .privateKey(keyRef),
            passphraseRef: passphraseRef,
            publicKeyFingerprint: input.privateKey.keyInfo.fingerprint,
            keyType: input.privateKey.keyInfo.keyType,
            sortIndex: StoreSupport.nextSortIndex(Self.keys(in: all).map(\.sortIndex))
        )
        context.insert(key)
        try StoreSupport.removeLedger(staged, in: context)
        do {
            try StoreSupport.save(context)
        } catch {
            StoreSupport.discardStaged(staged, store: secrets, in: context)
            throw error
        }
        return KeySnapshot(key)
    }

    public func update(_ id: UUID, _ edit: KeyEdit) throws -> KeySnapshot {
        let context = ModelContext(container)
        let key = try StoreSupport.key(in: context, id: id)
        let name = try StoreValidation.label(edit.name)
        if edit.privateKey != nil, key.passphraseRef != nil, edit.passphrase == nil {
            throw StoreError.passphraseChangeRequired
        }
        if case .set = edit.passphrase, edit.privateKey == nil, key.secret == nil {
            throw StoreError.passphraseNotAllowed
        }
        var staged: [UUID] = []
        do {
            if let privateKey = edit.privateKey {
                staged.append(try StoreSupport.stageSecret(privateKey.text, store: secrets, in: context))
            }
            if case .set(let passphrase) = edit.passphrase {
                staged.append(try StoreSupport.stageSecret(passphrase, store: secrets, in: context))
            }
        } catch {
            StoreSupport.discardStaged(staged, store: secrets, in: context)
            throw error
        }
        var retired: [UUID] = []
        key.name = name
        var next = staged.makeIterator()
        if let privateKey = edit.privateKey, let ref = next.next() {
            if let old = key.secret?.ref { retired.append(old) }
            key.secret = .privateKey(ref)
            key.publicKeyFingerprint = privateKey.keyInfo.fingerprint
            key.keyType = privateKey.keyInfo.keyType
        }
        switch edit.passphrase {
        case .set:
            if let old = key.passphraseRef { retired.append(old) }
            key.passphraseRef = next.next()
        case .remove:
            if let old = key.passphraseRef { retired.append(old) }
            key.passphraseRef = nil
        case nil:
            break
        }
        StoreSupport.insertLedger(retired, state: .retired, in: context)
        try StoreSupport.removeLedger(staged, in: context)
        do {
            try StoreSupport.save(context)
        } catch {
            StoreSupport.discardStaged(staged, store: secrets, in: context)
            throw error
        }
        try StoreSupport.deleteRetired(retired, store: secrets, in: context)
        return KeySnapshot(key)
    }

    public func delete(_ id: UUID) throws {
        let context = ModelContext(container)
        let key = try StoreSupport.key(in: context, id: id)
        for host in key.hosts where host.isCredentialMigrated {
            host.authMethodRaw = HostAuthMethod.ask.rawValue
        }
        let retired = [key.secret?.ref, key.passphraseRef].compactMap { $0 }
        StoreSupport.insertLedger(retired, state: .retired, in: context)
        context.delete(key)
        try StoreSupport.save(context)
        try StoreSupport.deleteRetired(retired, store: secrets, in: context)
    }

    public func reorder(_ ids: [UUID]) throws -> [KeySnapshot] {
        let context = ModelContext(container)
        try StoreSupport.reorder(Self.keys(in: context), ids: ids, idOf: \.id, setIndex: { $0.sortIndex = $1 })
        try StoreSupport.save(context)
        return try list()
    }

    public func secrets(for id: UUID) throws -> KeySecrets? {
        try StoreSupport.keySecrets(for: StoreSupport.key(in: ModelContext(container), id: id), store: secrets)
    }

    public func privateKey(for id: UUID) throws -> String? {
        let key = try StoreSupport.key(in: ModelContext(container), id: id)
        guard case .privateKey(let ref) = key.secret else { return nil }
        guard let value = try secrets.load(ref) else { throw StoreError.secretMissing }
        return value
    }

    public func passphrase(for id: UUID) throws -> String? {
        let key = try StoreSupport.key(in: ModelContext(container), id: id)
        guard let ref = key.passphraseRef else { return nil }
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
        let referenced: Set<UUID>
        do {
            referenced = try StoreSupport.referencedSecrets(in: context)
        } catch {
            throw StoreError.saveFailed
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
    static func keys(in context: ModelContext) throws -> [Identity] {
        keys(in: try context.fetch(FetchDescriptor<Identity>()))
    }

    static func keys(in all: [Identity]) -> [Identity] {
        all.filter { $0.kind == .key }
    }
}

extension NewKey: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "NewKey(name: \(name), privateKey: \(privateKey), passphrase: \(passphrase == nil ? "nil" : "<redacted>"))"
    }

    public var debugDescription: String { description }
}

extension KeyEdit: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        let key = privateKey.map(String.init(describing:)) ?? "nil"
        let phrase = passphrase.map(String.init(describing:)) ?? "nil"
        return "KeyEdit(name: \(name), privateKey: \(key), passphrase: \(phrase))"
    }

    public var debugDescription: String { description }
}
