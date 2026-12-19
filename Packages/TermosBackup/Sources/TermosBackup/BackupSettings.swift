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
    /// The name of the app accent color. Files of format 2 have none and restore "violet".
    public var accent = BackupSettings.defaultAccent

    public static let defaultAccent = "violet"

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case language, disconnectOnLock, defaultPalette, fontFamily, fontSize, cursorBlink
        case clipboardWritePolicy, confirmPaste, scrollbackLines, restoreForwardsAtLaunch
        case aiEnabled, aiPort, aiConfirmation, aiCloseBehavior, aiShowsTabs, homeLayout, hostSort, accent
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        language = try container.decode(String.self, forKey: .language)
        disconnectOnLock = try container.decode(Bool.self, forKey: .disconnectOnLock)
        defaultPalette = try container.decode(Int.self, forKey: .defaultPalette)
        fontFamily = try container.decode(String.self, forKey: .fontFamily)
        fontSize = try container.decode(Double.self, forKey: .fontSize)
        cursorBlink = try container.decode(Bool.self, forKey: .cursorBlink)
        clipboardWritePolicy = try container.decode(String.self, forKey: .clipboardWritePolicy)
        confirmPaste = try container.decode(Bool.self, forKey: .confirmPaste)
        scrollbackLines = try container.decode(Int.self, forKey: .scrollbackLines)
        restoreForwardsAtLaunch = try container.decode(Bool.self, forKey: .restoreForwardsAtLaunch)
        aiEnabled = try container.decode(Bool.self, forKey: .aiEnabled)
        aiPort = try container.decode(Int.self, forKey: .aiPort)
        aiConfirmation = try container.decode(String.self, forKey: .aiConfirmation)
        aiCloseBehavior = try container.decode(String.self, forKey: .aiCloseBehavior)
        aiShowsTabs = try container.decode(Bool.self, forKey: .aiShowsTabs)
        homeLayout = try container.decode(String.self, forKey: .homeLayout)
        hostSort = try container.decode(String.self, forKey: .hostSort)
        accent = try container.decodeIfPresent(String.self, forKey: .accent) ?? Self.defaultAccent
    }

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
            && Self.isAccentName(accent)
    }

    /// A lowercase ASCII name such as "violet" or "sky-blue"; the app falls back to its default
    /// accent for a name it does not know.
    private static func isAccentName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count)
            && name.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
    }
}
