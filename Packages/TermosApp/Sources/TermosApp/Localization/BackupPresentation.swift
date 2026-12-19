import Foundation
import TermosBackup
import TermosStore

extension BackupFlowFailure {
    func text(_ l: Localizer) -> String {
        switch self {
        case .backup(let error): error.text(l)
        case .passwordMismatch: l(.backupPasswordsDiffer)
        case .ownerAuthentication(.unavailable): l(.secretFailureNoAuth)
        case .ownerAuthentication: l(.secretFailureAuth)
        case .readFile: l(.backupErrorReadFile)
        case .writeFile: l(.backupErrorWriteFile)
        case .unexpected: l(.errorUnexpected)
        }
    }
}

extension BackupError {
    func text(_ l: Localizer) -> String {
        switch self {
        case .invalidPassword: l(.backupErrorInvalidPassword)
        case .unsupportedVersion(let version): l(.backupErrorVersion, Int(version))
        case .unsupportedEncryption: l(.backupErrorEncryptionFormat)
        case .damagedFile: l(.backupErrorDamaged)
        case .authenticationFailed: l(.backupErrorAuthentication)
        case .sizeLimit: l(.backupErrorSize)
        case .invalidContents: l(.backupErrorContents)
        case .encryptionFailed: l(.backupErrorEncryption)
        case .storeUnavailable: l(.backupErrorStoreUnavailable)
        case .secretStoreUnavailable: l(.backupErrorSecretStoreUnavailable)
        case .hostKeyStoreUnavailable: l(.backupErrorHostKeyStoreUnavailable)
        case .rollbackFailed: l(.backupErrorSecretRollback)
        case .hostKeyRollbackFailed: l(.backupErrorHostKeyRollback)
        case .stalePreview: l(.backupErrorStale)
        }
    }
}

extension BackupProblem {
    func text(_ l: Localizer, records: [BackupRecord]) -> String {
        func name(_ kind: BackupRecord.Kind, _ id: UUID) -> String {
            guard let record = records.first(where: { $0.kind == kind && $0.id == id }), !record.name.isEmpty else {
                return l(kind.label)
            }
            return record.name
        }

        switch self {
        case .invalidRecord(let kind, let id, let error): return l(.backupInvalidRecord, name(kind, id), l(error))
        case .duplicateRecord(let kind, let id): return l(.backupDuplicateRecord, name(kind, id))
        case .invalidHostKeys: return l(.backupInvalidHostKeys)
        case .invalidCredentials: return l(.backupInvalidCredentials)
        case .invalidSettings: return l(.backupInvalidSettings)
        case .invalidOrder(let kind, let id): return l(.backupInvalidOrder, name(kind, id))
        }
    }
}

extension BackupRecord.Kind {
    var label: L10n {
        switch self {
        case .folder: .backupKindFolder
        case .host: .backupKindHost
        case .key: .backupKindKey
        case .savedPassword: .backupKindSavedPassword
        case .forward: .backupKindForward
        case .route: .backupKindRoute
        }
    }

    var symbol: String {
        switch self {
        case .folder: "folder"
        case .host: "server.rack"
        case .key: "key"
        case .savedPassword: "ellipsis.rectangle"
        case .forward: "arrow.left.arrow.right"
        case .route: "point.topleft.down.to.point.bottomright.curvepath"
        }
    }
}
