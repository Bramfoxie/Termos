import Foundation
import Observation
import TermosStore

/// The draft behind the key editor: a private key with an optional passphrase that several
/// hosts may log in with.
@MainActor
@Observable
public final class KeyEditorModel: Identifiable {
    public enum Field: Hashable, Sendable {
        case name, key, passphrase, general
    }

    public enum KeyImportState: Equatable, Sendable {
        case empty
        case importing
        case imported(ImportedKey)
        case failed(StoreError)
    }

    public let id = UUID()
    public let keyID: UUID
    /// The saved key when editing; nil for a new one.
    public let original: KeySnapshot?

    public var name = "" { didSet { clearError(.name) } }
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
        keyID = UUID()
        original = nil
        name = suggestedName
    }

    public init(editing key: KeySnapshot, environment: AppEnvironment) {
        self.environment = environment
        keyID = key.id
        original = key
        name = key.name
    }

    public var isNew: Bool { original == nil }

    public var hasSavedKey: Bool { original?.hasPrivateKey == true }

    public var hasSavedPassphrase: Bool {
        original?.hasPassphrase == true && !removePassphrase
    }

    /// Hosts that log in with this key.
    public var hostsUsingKey: [HostSnapshot] {
        environment.library.hosts(using: keyID)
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
    public func save() async -> KeySnapshot? {
        guard validate() else { return nil }
        isSaving = true
        defer { isSaving = false }
        do {
            let saved: KeySnapshot
            if let original {
                saved = try await environment.keys.update(original.id, makeEdit(original: original))
            } else if let privateKey = newKey {
                saved = try await environment.keys.create(NewKey(
                    id: keyID, name: name, privateKey: privateKey, passphrase: passphrase.isEmpty ? nil : passphrase
                ))
            } else {
                errors = [.key: .secretRequired]
                return nil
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
        switch keyState {
        case .importing: found[.key] = .keyInfoRequired
        case .failed(let error): found[.key] = error
        case .empty: if !hasSavedKey { found[.key] = .secretRequired }
        case .imported: break
        }
        errors = found
        return found.isEmpty
    }

    private var newKey: PrivateKeyInput? {
        if case .imported(let info) = keyState { return PrivateKeyInput(text: keyText, keyInfo: info) }
        return nil
    }

    private func makeEdit(original: KeySnapshot) -> KeyEdit {
        let replacement = newKey
        var passphraseChange: PassphraseChange?
        if !passphrase.isEmpty {
            passphraseChange = .set(passphrase)
        } else if original.hasPassphrase && (removePassphrase || replacement != nil) {
            // A replaced key never inherits the passphrase of the key it replaces.
            passphraseChange = .remove
        }
        return KeyEdit(name: name, privateKey: replacement, passphrase: passphraseChange)
    }

    static func field(for error: StoreError) -> Field {
        switch error {
        case .emptyLabel: .name
        case .secretRequired, .notPrivateKey, .keyTooLarge, .keyImportFailed, .keyImportTimeout, .keyInfoRequired: .key
        case .passphraseNotAllowed, .passphraseChangeRequired: .passphrase
        default: .general
        }
    }
}
