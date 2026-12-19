import TermosCore

public enum StoreError: DomainError, Equatable {
    case emptyLabel
    case invalidHostname
    case invalidPort
    case invalidUsername
    case invalidBindAddress
    case incompleteRule
    case duplicateListenPort
    case jumpHostCycle
    case unknownFolder
    case unknownKey
    case unknownHost
    case folderKindMismatch
    /// The section does not exist or does not belong to the host's folder.
    case unknownSection
    case recordNotFound
    case secretRequired
    case secretNotAllowed
    case passphraseNotAllowed
    case secretChangeRequired
    case passphraseChangeRequired
    case keyInfoRequired
    case secretStoreUnavailable
    case secretReadFailed
    case secretAccessDenied
    case secretDeleteFailed
    case secretWriteFailed
    case secretListFailed
    case secretMissing
    case keyTooLarge
    case notPrivateKey
    case keyImportFailed
    case keyImportTimeout
    case saveFailed
    case invalidSymbol
    case invalidFontSize
    case invalidPalette
    case reorderMismatch
    case rulesCorrupt
    case invalidRouteName
    case invalidRouteDestination
    case invalidRouteInterface

    public var code: String {
        switch self {
        case .emptyLabel: return "store.emptyLabel"
        case .invalidHostname: return "store.invalidHostname"
        case .invalidPort: return "store.invalidPort"
        case .invalidUsername: return "store.invalidUsername"
        case .invalidBindAddress: return "store.invalidBindAddress"
        case .incompleteRule: return "store.incompleteRule"
        case .duplicateListenPort: return "store.duplicateListenPort"
        case .jumpHostCycle: return "store.jumpHostCycle"
        case .unknownFolder: return "store.unknownFolder"
        case .unknownKey: return "store.unknownKey"
        case .unknownHost: return "store.unknownHost"
        case .folderKindMismatch: return "store.folderKindMismatch"
        case .unknownSection: return "store.unknownSection"
        case .recordNotFound: return "store.recordNotFound"
        case .secretRequired: return "store.secretRequired"
        case .secretNotAllowed: return "store.secretNotAllowed"
        case .secretChangeRequired: return "store.secretChangeRequired"
        case .passphraseChangeRequired: return "store.passphraseChangeRequired"
        case .passphraseNotAllowed: return "store.passphraseNotAllowed"
        case .keyInfoRequired: return "store.keyInfoRequired"
        case .secretStoreUnavailable: return "store.secretStoreUnavailable"
        case .secretReadFailed: return "store.secretReadFailed"
        case .secretAccessDenied: return "store.secretAccessDenied"
        case .secretDeleteFailed: return "store.secretDeleteFailed"
        case .secretWriteFailed: return "store.secretWriteFailed"
        case .secretListFailed: return "store.secretListFailed"
        case .secretMissing: return "store.secretMissing"
        case .keyTooLarge: return "store.keyTooLarge"
        case .notPrivateKey: return "store.notPrivateKey"
        case .keyImportFailed: return "store.keyImportFailed"
        case .keyImportTimeout: return "store.keyImportTimeout"
        case .saveFailed: return "store.saveFailed"
        case .invalidSymbol: return "store.invalidSymbol"
        case .invalidFontSize: return "store.invalidFontSize"
        case .invalidPalette: return "store.invalidPalette"
        case .reorderMismatch: return "store.reorderMismatch"
        case .rulesCorrupt: return "store.rulesCorrupt"
        case .invalidRouteName: return "store.invalidRouteName"
        case .invalidRouteDestination: return "store.invalidRouteDestination"
        case .invalidRouteInterface: return "store.invalidRouteInterface"
        }
    }

    public var messageKey: String {
        switch self {
        case .emptyLabel: return "store.error.emptyLabel"
        case .invalidHostname: return "store.error.invalidHostname"
        case .invalidPort: return "store.error.invalidPort"
        case .invalidUsername: return "store.error.invalidUsername"
        case .invalidBindAddress: return "store.error.invalidBindAddress"
        case .incompleteRule: return "store.error.incompleteRule"
        case .duplicateListenPort: return "store.error.duplicateListenPort"
        case .jumpHostCycle: return "store.error.jumpHostCycle"
        case .unknownFolder: return "store.error.unknownFolder"
        case .unknownKey: return "store.error.unknownKey"
        case .unknownHost: return "store.error.unknownHost"
        case .folderKindMismatch: return "store.error.folderKindMismatch"
        case .unknownSection: return "store.error.unknownSection"
        case .recordNotFound: return "store.error.recordNotFound"
        case .secretRequired: return "store.error.secretRequired"
        case .secretNotAllowed: return "store.error.secretNotAllowed"
        case .secretChangeRequired: return "store.error.secretChangeRequired"
        case .passphraseChangeRequired: return "store.error.passphraseChangeRequired"
        case .passphraseNotAllowed: return "store.error.passphraseNotAllowed"
        case .keyInfoRequired: return "store.error.keyInfoRequired"
        case .secretStoreUnavailable: return "store.error.secretStoreUnavailable"
        case .secretReadFailed: return "store.error.secretReadFailed"
        case .secretAccessDenied: return "store.error.secretAccessDenied"
        case .secretDeleteFailed: return "store.error.secretDeleteFailed"
        case .secretWriteFailed: return "store.error.secretWriteFailed"
        case .secretListFailed: return "store.error.secretListFailed"
        case .secretMissing: return "store.error.secretMissing"
        case .keyTooLarge: return "store.error.keyTooLarge"
        case .notPrivateKey: return "store.error.notPrivateKey"
        case .keyImportFailed: return "store.error.keyImportFailed"
        case .keyImportTimeout: return "store.error.keyImportTimeout"
        case .saveFailed: return "store.error.saveFailed"
        case .invalidSymbol: return "store.error.invalidSymbol"
        case .invalidFontSize: return "store.error.invalidFontSize"
        case .invalidPalette: return "store.error.invalidPalette"
        case .reorderMismatch: return "store.error.reorderMismatch"
        case .rulesCorrupt: return "store.error.rulesCorrupt"
        case .invalidRouteName: return "store.error.invalidRouteName"
        case .invalidRouteDestination: return "store.error.invalidRouteDestination"
        case .invalidRouteInterface: return "store.error.invalidRouteInterface"
        }
    }
}
