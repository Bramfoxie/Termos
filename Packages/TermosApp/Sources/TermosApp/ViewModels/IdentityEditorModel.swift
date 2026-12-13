import Foundation
import Observation
import TermosStore

/// The draft behind the identity editor: a reusable login with a user name and a password,
/// a private key, or the SSH agent.
@MainActor
@Observable
public final class IdentityEditorModel: Identifiable {
    public enum Field: Hashable, Sendable {
        case name, username, password, key, passphrase, general
    }

    public enum KeyImportState: Equatable, Sendable {
        case empty
        case importing
        case imported(ImportedKey)
        case failed(StoreError)
    }

    public let id = UUID()
    public let identityID: UUID
    /// The saved identity when editing; nil for a new one.
    public let original: IdentitySnapshot?

    public var name = "" { didSet { clearError(.name) } }
    public var username = "" { didSet { clearError(.username) } }
    public var kind: IdentityKind = .key
    /// A new password. Empty while editing keeps the saved one.
    public var password = "" { didSet { clearError(.password) } }
    /// A password identity that keeps no password: every connection asks for it.
    public var asksEveryTime = false { didSet { clearError(.password) } }
    /// The private key text of a newly imported key.
    public private(set) var keyText = ""
    public private(set) var keyState: KeyImportState = .empty
    /// A new passphrase. Empty while editing keeps the saved one unless `removePassphrase`.
    public var passphrase = "" { didSet { clearError(.passphrase) } }
    public var removePassphrase = false

    public private(set) var errors: [Field: StoreError] = [:]
    public private(set) var isSaving = false

    @ObservationIgnored private let environment: AppEnvironment
    @ObservationIgnored private var importGeneration = 0

    public init(new environment: AppEnvironment, suggestedName: String = "") {
        self.environment = environment
        identityID = UUID()
        original = nil
        name = suggestedName
    }

    public init(editing identity: IdentitySnapshot, environment: AppEnvironment) {
        self.environment = environment
        identityID = identity.id
        original = identity
        name = identity.name
        username = identity.username
        kind = identity.kind
        asksEveryTime = identity.kind == .password && !identity.hasSecret
    }

    public var isNew: Bool { original == nil }

    /// True when the saved identity already has a secret of the selected kind.
    public var hasSavedSecret: Bool {
        guard let original, original.kind == kind else { return false }
        return original.hasSecret
    }

    public var hasSavedPassphrase: Bool {
        guard let original, original.kind == .key, kind == .key else { return false }
        return original.hasPassphrase && !removePassphrase
    }

    /// Hosts that log in with this identity.
    public var hostsUsingIdentity: [HostSnapshot] {
        environment.library.hosts(using: identityID)
    }

    public func error(_ field: Field) -> StoreError? { errors[field] }

    private func clearError(_ field: Field) {
        if errors[field] != nil { errors[field] = nil }
    }

    /// Reads and checks a private key file chosen by the user.
    public func importKey(from url: URL) async {
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: StoreValidation.maxKeyBytes + 1) ?? Data()
        } catch {
            keyState = .failed(.keyImportFailed)
            errors[.key] = .keyImportFailed
            return
        }
        guard data.count <= StoreValidation.maxKeyBytes else {
            keyState = .failed(.keyTooLarge)
            errors[.key] = .keyTooLarge
            return
        }
        await importKey(text: String(decoding: data, as: UTF8.self))
    }

    /// Checks pasted private key text.
    public func importKey(text: String) async {
        importGeneration += 1
        let generation = importGeneration
        keyState = .importing
        errors[.key] = nil
        do {
            let info = try await KeyImport.importKey(Data(text.utf8))
            guard generation == importGeneration else { return }
            keyText = text
            keyState = .imported(info)
        } catch {
            guard generation == importGeneration else { return }
            let storeError = error as? StoreError ?? .keyImportFailed
            keyText = ""
            keyState = .failed(storeError)
            errors[.key] = storeError
        }
    }

    public func clearImportedKey() {
        importGeneration += 1
        keyText = ""
        keyState = .empty
        errors[.key] = nil
    }

    @discardableResult
    public func save() async -> IdentitySnapshot? {
        guard validate() else { return nil }
        isSaving = true
        defer { isSaving = false }
        do {
            let saved: IdentitySnapshot
            if let original {
                saved = try await environment.identities.update(original.id, makeEdit(original: original))
            } else {
                saved = try await environment.identities.create(NewIdentity(
                    id: identityID,
                    name: name,
                    username: username,
                    kind: kind,
                    secret: newSecret,
                    passphrase: kind == .key && !passphrase.isEmpty ? passphrase : nil
                ))
            }
            await environment.library.reload()
            return saved
        } catch let error as StoreError {
            errors = [Self.field(for: error): error]
            return nil
        } catch {
            errors = [.general: .saveFailed]
            return nil
        }
    }

    @discardableResult
    public func validate() -> Bool {
        var found: [Field: StoreError] = [:]
        do { try StoreValidation.label(name) } catch { found[.name] = .emptyLabel }
        do { try StoreValidation.username(username) } catch { found[.username] = .invalidUsername }
        switch kind {
        case .password:
            if !asksEveryTime && password.isEmpty && !hasSavedSecret { found[.password] = .secretRequired }
        case .key:
            switch keyState {
            case .importing: found[.key] = .keyInfoRequired
            case .failed(let error): found[.key] = error
            case .empty: if !hasSavedSecret { found[.key] = .secretRequired }
            case .imported: break
            }
        case .agent:
            break
        }
        errors = found
        return found.isEmpty
    }

    private var newSecret: SecretInput? {
        switch kind {
        case .password:
            return asksEveryTime || password.isEmpty ? nil : .password(password)
        case .key:
            if case .imported(let info) = keyState { return .privateKey(text: keyText, keyInfo: info) }
            return nil
        case .agent:
            return nil
        }
    }

    private func makeEdit(original: IdentitySnapshot) -> IdentityEdit {
        let secret = newSecret
        var secretChange: SecretChange? = secret.map { .set($0) }
        if kind == .agent || (kind == .password && asksEveryTime), original.hasSecret { secretChange = .remove }
        var passphraseChange: PassphraseChange?
        if kind == .key {
            if !passphrase.isEmpty {
                passphraseChange = .set(passphrase)
            } else if original.hasPassphrase && (removePassphrase || secret != nil) {
                // A replaced key never inherits the passphrase of the key it replaces.
                passphraseChange = .remove
            }
        } else if original.hasPassphrase {
            passphraseChange = .remove
        }
        return IdentityEdit(name: name, username: username, kind: kind, secret: secretChange, passphrase: passphraseChange)
    }

    static func field(for error: StoreError) -> Field {
        switch error {
        case .emptyLabel: .name
        case .invalidUsername: .username
        case .secretRequired, .secretNotAllowed, .secretChangeRequired:
            .general
        case .notPrivateKey, .keyTooLarge, .keyImportFailed, .keyImportTimeout, .keyInfoRequired: .key
        case .passphraseNotAllowed, .passphraseChangeRequired: .passphrase
        default: .general
        }
    }
}
