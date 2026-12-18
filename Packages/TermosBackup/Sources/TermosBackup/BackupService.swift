import Foundation
import TermosStore

public enum BackupError: LocalizedError, Equatable, Sendable {
    case invalidPassword
    case unsupportedVersion(UInt16)
    case unsupportedEncryption
    case damagedFile
    case authenticationFailed
    case sizeLimit
    case invalidContents
    case encryptionFailed
    case storeUnavailable
    case secretStoreUnavailable
    case hostKeyStoreUnavailable
    case rollbackFailed
    case hostKeyRollbackFailed
    case stalePreview

    public var errorDescription: String? {
        switch self {
        case .invalidPassword: "Use a password between 1 and 1024 UTF-8 bytes."
        case .unsupportedVersion(let version): "This version of Termos cannot read backup format \(version)."
        case .unsupportedEncryption: "This backup uses unsupported encryption parameters."
        case .damagedFile: "The backup file is damaged or incomplete."
        case .authenticationFailed: "The password is incorrect or the backup failed authentication."
        case .sizeLimit: "The backup exceeds the size limit."
        case .invalidContents: "The backup contents are invalid."
        case .encryptionFailed: "Termos could not encrypt or decrypt the backup."
        case .storeUnavailable: "Termos could not access the library."
        case .secretStoreUnavailable: "Termos could not access stored credentials."
        case .hostKeyStoreUnavailable: "Termos could not access saved SSH host keys."
        case .rollbackFailed: "Termos could not remove all staged credentials after restore failed."
        case .hostKeyRollbackFailed: "Termos could not revert saved SSH host keys after restore failed."
        case .stalePreview: "The library changed. Inspect the backup again before restoring."
        }
    }
}

public enum BackupApplyMode: Sendable, CaseIterable {
    case addMissing
    case replaceMatching
}

public struct BackupExportOptions: Sendable {
    public var includeSecrets: Bool

    public init(includeSecrets: Bool = false) {
        self.includeSecrets = includeSecrets
    }
}

public struct BackupRecord: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case folder, host, identity, forward, route
    }

    public let kind: Kind
    public let id: UUID
    public let name: String

    public init(kind: Kind, id: UUID, name: String) {
        self.kind = kind
        self.id = id
        self.name = name
    }
}

public enum BackupProblem: Sendable, Equatable {
    case invalidRecord(BackupRecord.Kind, UUID, StoreError)
    case duplicateRecord(BackupRecord.Kind, UUID)
    case invalidHostKeys
    case invalidCredentials
    case invalidSettings
    case invalidOrder(BackupRecord.Kind, UUID)
}

public struct BackupPreview: Sendable, Equatable {
    public let newRecords: [BackupRecord]
    public let existingRecords: [BackupRecord]
    public let identitiesWithoutSecrets: [BackupRecord]
    public let problems: [BackupProblem]
    public let replacesSettings: Bool

    public init(
        newRecords: [BackupRecord], existingRecords: [BackupRecord], identitiesWithoutSecrets: [BackupRecord],
        problems: [BackupProblem], replacesSettings: Bool
    ) {
        self.newRecords = newRecords
        self.existingRecords = existingRecords
        self.identitiesWithoutSecrets = identitiesWithoutSecrets
        self.problems = problems
        self.replacesSettings = replacesSettings
    }
}

public struct BackupInspection: Sendable, CustomReflectable {
    fileprivate let payload: BackupPayload
    fileprivate let destination: LibraryArchive
    fileprivate let serviceID: UUID
    fileprivate let addMissing: BackupPreview
    fileprivate let replaceMatching: BackupPreview

    public func preview(for mode: BackupApplyMode) -> BackupPreview {
        switch mode {
        case .addMissing: addMissing
        case .replaceMatching: replaceMatching
        }
    }

    public var customMirror: Mirror {
        Mirror(self, children: ["addMissing": addMissing, "replaceMatching": replaceMatching])
    }
}

public struct BackupApplyResult: Sendable, Equatable {
    public let restored: [BackupRecord]
    public let identitiesWithoutSecrets: [BackupRecord]
    /// The caller applies these AppSettings values after the library commit.
    public let settings: BackupSettings?

    public init(restored: [BackupRecord], identitiesWithoutSecrets: [BackupRecord], settings: BackupSettings?) {
        self.restored = restored
        self.identitiesWithoutSecrets = identitiesWithoutSecrets
        self.settings = settings
    }
}

struct BackupPayload: Codable, Sendable {
    let archive: LibraryArchive
    let credentials: [UUID: IdentityCredentials]
    let hostKeys: [BackupHostKey]
    let settings: BackupSettings
}

public struct BackupService: Sendable {
    public static let fileExtension = "termosbackup"
    public static let maximumFileSize = BackupEnvelope.maximumPayloadSize + BackupEnvelope.overhead

    private let id = UUID()
    private let library: any LibraryArchiveRepository
    private let secrets: any SecretStore
    private let hostKeys: any BackupHostKeyStore

    public init(library: any LibraryArchiveRepository, secrets: any SecretStore, hostKeys: any BackupHostKeyStore) {
        self.library = library
        self.secrets = secrets
        self.hostKeys = hostKeys
    }

    @concurrent
    public func export(
        password: String, settings: BackupSettings, options: BackupExportOptions = .init()
    ) async throws -> Data {
        let payload = try await capture(settings: settings, includeSecrets: options.includeSecrets)
        try Task.checkCancellation()
        let plaintext: Data
        do { plaintext = try JSONEncoder().encode(payload) }
        catch { throw BackupError.invalidContents }
        return try BackupEnvelope.seal(plaintext, password: password)
    }

    @concurrent
    public func inspect(_ data: Data, password: String) async throws -> BackupInspection {
        let plaintext = try BackupEnvelope.open(data, password: password)
        try Task.checkCancellation()
        let payload: BackupPayload
        do { payload = try JSONDecoder().decode(BackupPayload.self, from: plaintext) }
        catch { throw BackupError.invalidContents }
        try BackupValidation.checkLimits(payload)
        let destination = try await snapshot()
        let validation = BackupValidation(payload: payload, destination: destination)
        return BackupInspection(
            payload: payload, destination: destination, serviceID: id,
            addMissing: validation.preview(for: .addMissing),
            replaceMatching: validation.preview(for: .replaceMatching)
        )
    }

    @StoreActor
    public func apply(_ inspection: BackupInspection, mode: BackupApplyMode) throws -> BackupApplyResult {
        guard inspection.serviceID == id else { throw BackupError.stalePreview }
        let preview = inspection.preview(for: mode)
        guard preview.problems.isEmpty else { throw BackupError.invalidContents }

        let current = try snapshot()
        guard current == inspection.destination else { throw BackupError.stalePreview }
        let archive = inspection.payload.archive.selected(for: mode, current: current)
        let endpoints = Set(archive.hosts.map(BackupEndpoint.init))
        let keys = inspection.payload.hostKeys.filter { endpoints.contains($0.endpoint) }
        let credentials = inspection.payload.credentials
        try Task.checkCancellation()
        do {
            if keys.isEmpty {
                try library.restore(archive, credentials: credentials, in: secrets)
            } else {
                try hostKeys.restore(keys, mode: mode) {
                    try library.restore(archive, credentials: credentials, in: secrets)
                }
            }
        } catch LibraryRestoreError.store {
            throw BackupError.storeUnavailable
        } catch LibraryRestoreError.secretStore {
            throw BackupError.secretStoreUnavailable
        } catch LibraryRestoreError.secretRollback {
            throw BackupError.rollbackFailed
        } catch let error as BackupError {
            throw error
        } catch {
            throw BackupError.hostKeyStoreUnavailable
        }

        let restored = mode == .addMissing ? preview.newRecords : preview.newRecords + preview.existingRecords
        return BackupApplyResult(
            restored: restored, identitiesWithoutSecrets: preview.identitiesWithoutSecrets,
            settings: preview.replacesSettings ? inspection.payload.settings : nil
        )
    }

    @StoreActor
    private func snapshot() throws -> LibraryArchive {
        do { return try library.snapshot().ordered }
        catch { throw BackupError.storeUnavailable }
    }

    @StoreActor
    private func capture(settings: BackupSettings, includeSecrets: Bool) throws -> BackupPayload {
        let archive = try snapshot()
        var credentials: [UUID: IdentityCredentials] = [:]
        if includeSecrets {
            do {
                for identity in archive.identities where identity.hasSecret || identity.hasPassphrase {
                    try Task.checkCancellation()
                    credentials[identity.id] = try library.credentials(for: identity.id, in: secrets)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw BackupError.secretStoreUnavailable
            }
        }
        let keys: [BackupHostKey]
        do { keys = try hostKeys.keys(for: Set(archive.hosts.map(BackupEndpoint.init))) }
        catch let error as BackupError { throw error }
        catch { throw BackupError.hostKeyStoreUnavailable }
        let payload = BackupPayload(archive: archive, credentials: credentials, hostKeys: keys, settings: settings)
        try BackupValidation.checkLimits(payload)
        let validation = BackupValidation(payload: payload, destination: LibraryArchive())
        guard validation.preview(for: .replaceMatching).problems.isEmpty else { throw BackupError.invalidContents }
        return payload
    }
}
