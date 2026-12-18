import Foundation
import TermosStore

extension HostEdit {
    @StoreActor static func modify(
        _ id: UUID, in hosts: any HostRepository, _ change: @Sendable (inout HostEdit) throws -> Void
    ) throws -> HostSnapshot {
        var edit = HostEdit(try hosts.get(id))
        try change(&edit)
        return try hosts.update(id, edit)
    }

    /// An edit that writes `host` back unchanged; callers then change single fields.
    init(_ host: HostSnapshot) {
        self.init(
            label: host.label,
            hostname: host.hostname,
            port: host.port,
            folderID: host.folderID,
            identityID: host.identityID,
            usernameOverride: host.usernameOverride,
            jumpHostID: host.jumpHostID,
            symbol: host.symbol,
            tint: host.tint,
            paletteID: host.paletteID,
            fontFamily: host.fontFamily,
            fontSize: host.fontSize,
            startupCommand: host.startupCommand,
            aiVisible: host.aiVisible,
            aiConfirmation: host.aiConfirmation,
            aiTab: host.aiTab
        )
    }
}

extension NewHost {
    /// A copy of `host` under a new id and `label`.
    init(copying host: HostSnapshot, label: String) {
        self.init(
            label: label,
            hostname: host.hostname,
            port: host.port,
            folderID: host.folderID,
            identityID: host.identityID,
            usernameOverride: host.usernameOverride,
            jumpHostID: host.jumpHostID,
            symbol: host.symbol,
            tint: host.tint,
            paletteID: host.paletteID,
            fontFamily: host.fontFamily,
            fontSize: host.fontSize,
            startupCommand: host.startupCommand,
            aiVisible: host.aiVisible,
            aiConfirmation: host.aiConfirmation,
            aiTab: host.aiTab
        )
    }
}

extension ForwardEdit {
    init(_ forward: ForwardSnapshot) {
        self.init(
            name: forward.name,
            hostID: forward.hostID,
            folderID: forward.folderID,
            kind: forward.kind,
            rules: forward.rules,
            enabled: forward.enabled,
            autoStart: forward.autoStart,
            tint: forward.tint
        )
    }
}

/// Errors raised by the app layer, next to `StoreError`.
public enum AppError: Error, Sendable, Equatable {
    case invalidPortText
    case invalidFontSizeText
    case keyFileUnreadable
}

/// An error that has a localized message in the String Catalog.
protocol StoreErrorMessage {
    var l10n: L10n { get }
}

extension StoreError: StoreErrorMessage {
    var l10n: L10n { L10n(rawValue: messageKey) ?? .errorUnexpected }
}

extension AppError: StoreErrorMessage {
    var l10n: L10n {
        switch self {
        case .invalidPortText: .storeErrorInvalidPort
        case .invalidFontSizeText: .storeErrorInvalidFontSize
        case .keyFileUnreadable: .errorKeyFileUnreadable
        }
    }
}

