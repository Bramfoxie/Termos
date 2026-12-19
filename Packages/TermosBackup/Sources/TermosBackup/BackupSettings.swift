import Foundation
import TermosStore

public struct BackupSettings: Codable, Sendable, Equatable {
    public var language = AppLanguage.system.rawValue
    public var disconnectOnLock = false
    public var defaultPalette = TerminalPaletteChoice.automatic.rawValue
    public var fontFamily = AppSettingsLimits.defaultFontFamily
    public var fontSize = AppSettingsLimits.defaultFontSize
    public var cursorBlink = true
    public var clipboardWritePolicy = ClipboardWritePolicy.ask.rawValue
    public var confirmPaste = true
    public var scrollbackLines = AppSettingsLimits.defaultScrollbackLines
    public var restoreForwardsAtLaunch = true
    public var aiEnabled = false
    public var aiPort = AppSettingsLimits.defaultAIPort
    public var aiConfirmation = AICommandConfirmation.confirmEach.rawValue
    public var aiCloseBehavior = AICloseBehavior.ask.rawValue
    public var aiShowsTabs = true
    public var homeLayout = CollectionLayout.grid.rawValue
    public var hostSort = HostSortOrder.manual.rawValue

    public init() {}

    var isValid: Bool {
        AppLanguage.allCases.map(\.rawValue).contains(language)
            && TerminalPaletteChoice.allCases.map(\.rawValue).contains(defaultPalette)
            && !fontFamily.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && AppSettingsLimits.fontSizeRange.contains(fontSize)
            && ClipboardWritePolicy.allCases.map(\.rawValue).contains(clipboardWritePolicy)
            && AppSettingsLimits.scrollbackRange.contains(scrollbackLines)
            && AppSettingsLimits.aiPortRange.contains(aiPort)
            && AICommandConfirmation.allCases.map(\.rawValue).contains(aiConfirmation)
            && AICloseBehavior.allCases.map(\.rawValue).contains(aiCloseBehavior)
            && CollectionLayout.allCases.map(\.rawValue).contains(homeLayout)
            && HostSortOrder.allCases.map(\.rawValue).contains(hostSort)
    }
}
