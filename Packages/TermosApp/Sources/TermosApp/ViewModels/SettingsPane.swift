import Foundation
import Observation

/// A pane of the settings window.
public enum SettingsPane: String, CaseIterable, Identifiable, Sendable {
    case general, terminal, forwarding, aiAccess, security, backup, about

    public var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .terminal: "apple.terminal"
        case .forwarding: "arrow.left.arrow.right"
        case .aiAccess: "sparkles"
        case .security: "lock"
        case .backup: "externaldrive.badge.timemachine"
        case .about: "info.circle"
        }
    }

    var title: L10n {
        switch self {
        case .general: .settingsGeneral
        case .terminal: .settingsTerminal
        case .forwarding: .settingsForwarding
        case .aiAccess: .settingsAIAccess
        case .security: .settingsSecurity
        case .backup: .backupTitle
        case .about: .settingsAbout
        }
    }

    /// Words the sidebar search matches besides the title.
    var keywords: L10n {
        switch self {
        case .general: .settingsGeneralKeywords
        case .terminal: .settingsTerminalKeywords
        case .forwarding: .settingsForwardingKeywords
        case .aiAccess: .settingsAIAccessKeywords
        case .security: .settingsSecurityKeywords
        case .backup: .backupKeywords
        case .about: .settingsAboutKeywords
        }
    }
}

/// The pane the settings window shows. It outlives the window, so a menu command can choose
/// the pane before the window opens or while it shows another one.
@MainActor
@Observable
public final class SettingsNavigation {
    public var pane: SettingsPane = .general

    public init() {}

    /// Shows `pane` and brings up the settings window with `openWindow`.
    public func open(_ pane: SettingsPane, openWindow: () -> Void) {
        self.pane = pane
        openWindow()
    }

    /// Whether the window shows the store problem instead of `pane`. Only About works without
    /// the store.
    static func showsStoreProblem(for pane: SettingsPane, status: RecordStorageStatus) -> Bool {
        status.isUnavailable && pane != .about
    }
}

/// A host that a window other than a main one asked to edit. The editor is a sheet of a main
/// window, so one of them takes the request.
@MainActor
@Observable
public final class HostEditRequests {
    public private(set) var host: UUID?

    public init() {}

    /// Asks for the editor of `host`; `openWindow` runs when no main window can take the request.
    public func ask(_ host: UUID, mainWindows: [UUID], openWindow: () -> Void) {
        self.host = host
        if mainWindows.isEmpty { openWindow() }
    }

    func take() -> UUID? {
        defer { host = nil }
        return host
    }
}
