import Foundation

/// A pane of the settings window.
public enum SettingsPane: String, CaseIterable, Identifiable, Sendable {
    case general, terminal, forwarding, aiAccess, security, about

    public var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .terminal: "apple.terminal"
        case .forwarding: "arrow.left.arrow.right"
        case .aiAccess: "sparkles"
        case .security: "lock"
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
        case .about: .settingsAboutKeywords
        }
    }
}
