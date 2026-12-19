import Foundation
import TermosStore

public enum BackupError: Error, Equatable, Sendable {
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
        case folder, host, key, savedPassword, forward, route
    }

    public let kind: Kind
    public let id: UUID
    public let name: String
    /// The SF Symbol of a folder record; nil for other kinds.
    public let folderSymbol: String?

    public init(kind: Kind, id: UUID, name: String, folderSymbol: String? = nil) {
        self.kind = kind
        self.id = id
        self.name = name
        self.folderSymbol = folderSymbol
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
    /// Restored keys, host passwords and saved passwords whose secret is neither in the file nor
    /// already in the destination.
    public let recordsWithoutSecrets: [BackupRecord]
    public let problems: [BackupProblem]
    public let replacesSettings: Bool

    public init(
        newRecords: [BackupRecord], existingRecords: [BackupRecord], recordsWithoutSecrets: [BackupRecord],
        problems: [BackupProblem], replacesSettings: Bool
    ) {
        self.newRecords = newRecords
        self.existingRecords = existingRecords
        self.recordsWithoutSecrets = recordsWithoutSecrets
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
    public let recordsWithoutSecrets: [BackupRecord]
    /// The caller applies these AppSettings values after the library commit.
    public let settings: BackupSettings?

    public init(restored: [BackupRecord], recordsWithoutSecrets: [BackupRecord], settings: BackupSettings?) {
        self.restored = restored
        self.recordsWithoutSecrets = recordsWithoutSecrets
        self.settings = settings
    }
}

struct BackupPayload: Codable, Sendable {
    /// Format 3 adds the accent setting and folder sections. Format 2 files decode with the
    /// defaults of what they lack: the accent "violet" and folders without sections.
    static let currentFormat = 3

    let format: Int
    let archive: LibraryArchive
    let secrets: ArchiveSecrets
    let hostKeys: [BackupHostKey]
    let settings: BackupSettings

    init(archive: LibraryArchive, secrets: ArchiveSecrets, hostKeys: [BackupHostKey], settings: BackupSettings) {
        self.format = Self.currentFormat
        self.archive = archive
        self.secrets = secrets
        self.hostKeys = hostKeys
        self.settings = settings
    }

    static func decode(_ plaintext: Data, envelopeVersion: UInt16) throws -> BackupPayload {
        let decoder = JSONDecoder()
        do {
            if envelopeVersion == 1 {
                return try decoder.decode(LegacyBackupPayload.self, from: plaintext).converted()
            }
            let payload = try decoder.decode(BackupPayload.self, from: plaintext)
            guard payload.format == Int(envelopeVersion) else { throw BackupError.invalidContents }
            return payload
        } catch let error as BackupError {
            throw error
        } catch {
            throw BackupError.invalidContents
        }
    }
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
        let file = try BackupEnvelope.open(data, password: password)
        try Task.checkCancellation()
        let payload = try BackupPayload.decode(file.plaintext, envelopeVersion: file.version)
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
        let archiveSecrets = inspection.payload.secrets
        try Task.checkCancellation()
        do {
            if keys.isEmpty {
                try library.restore(archive, secrets: archiveSecrets, in: secrets)
            } else {
                try hostKeys.restore(keys, mode: mode) {
                    try library.restore(archive, secrets: archiveSecrets, in: secrets)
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
            restored: restored, recordsWithoutSecrets: preview.recordsWithoutSecrets,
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
        var archiveSecrets = ArchiveSecrets()
        if includeSecrets {
            do {
                archiveSecrets = try library.secrets(of: archive, in: secrets)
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
        let payload = BackupPayload(archive: archive, secrets: archiveSecrets, hostKeys: keys, settings: settings)
        try BackupValidation.checkLimits(payload)
        let validation = BackupValidation(payload: payload, destination: LibraryArchive())
        guard validation.preview(for: .replaceMatching).problems.isEmpty else { throw BackupError.invalidContents }
        return payload
    }
}
