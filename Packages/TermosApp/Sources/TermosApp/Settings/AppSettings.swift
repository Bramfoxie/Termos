import Foundation
import Observation
import TermosDesign
import TermosStore

/// User preferences, stored in a UserDefaults suite.
///
/// Every property writes through on change. Values read back from defaults are clamped to
/// their documented ranges, so a hand-edited defaults file cannot put the app in a state the
/// settings window cannot show.
@MainActor
@Observable
public final class AppSettings {
    /// The sizes TerminalAppearance.fontSizeRange allows.
    public static let fontSizeRange: ClosedRange<Double> = AppSettingsLimits.fontSizeRange
    public static let scrollbackRange: ClosedRange<Int> = AppSettingsLimits.scrollbackRange
    public static let aiPortRange: ClosedRange<Int> = AppSettingsLimits.aiPortRange
    public static let defaultAIPort = AppSettingsLimits.defaultAIPort
    public static let defaultFontFamily = AppSettingsLimits.defaultFontFamily

    enum Key {
        static let language = "termos.language"
        static let accent = "termos.appearance.accent"
        static let disconnectOnLock = "termos.lifecycle.disconnectOnLock"
        static let defaultPalette = "termos.terminal.defaultPalette"
        static let fontFamily = "termos.terminal.fontFamily"
        static let fontSize = "termos.terminal.fontSize"
        static let cursorBlink = "termos.terminal.cursorBlink"
        static let clipboardWrite = "termos.terminal.clipboardWrite"
        static let confirmPaste = "termos.terminal.confirmPaste"
        static let scrollback = "termos.terminal.scrollbackLines"
        static let restoreForwards = "termos.forwards.restoreAtLaunch"
        static let aiEnabled = "termos.ai.enabled"
        static let aiPort = "termos.ai.port"
        static let aiConfirmation = "termos.ai.confirmation"
        static let aiCloseBehavior = "termos.ai.closeBehavior"
        static let aiShowsTabs = "termos.ai.showTabs"
        static let homeLayout = "termos.ui.homeLayout"
        static let hostSort = "termos.ui.hostSort"
    }

    @ObservationIgnored private let defaults: UserDefaults

    public var language: AppLanguage { didSet { defaults.set(language.rawValue, forKey: Key.language) } }
    public var accent: PrismAccent { didSet { defaults.set(accent.rawValue, forKey: Key.accent) } }
    public var disconnectOnLock: Bool { didSet { defaults.set(disconnectOnLock, forKey: Key.disconnectOnLock) } }
    public var defaultPalette: TerminalPaletteChoice { didSet { defaults.set(defaultPalette.rawValue, forKey: Key.defaultPalette) } }
    public var fontFamily: String { didSet { defaults.set(fontFamily, forKey: Key.fontFamily) } }
    public var fontSize: Double {
        get { access(keyPath: \.fontSize); return fontSizeStorage }
        set {
            withMutation(keyPath: \.fontSize) { fontSizeStorage = Self.clamp(newValue, to: Self.fontSizeRange) }
            defaults.set(fontSizeStorage, forKey: Key.fontSize)
        }
    }
    @ObservationIgnored private var fontSizeStorage: Double
    public var cursorBlink: Bool { didSet { defaults.set(cursorBlink, forKey: Key.cursorBlink) } }
    public var clipboardWritePolicy: ClipboardWritePolicy { didSet { defaults.set(clipboardWritePolicy.rawValue, forKey: Key.clipboardWrite) } }
    public var confirmPaste: Bool { didSet { defaults.set(confirmPaste, forKey: Key.confirmPaste) } }
    public var scrollbackLines: Int {
        get { access(keyPath: \.scrollbackLines); return scrollbackLinesStorage }
        set {
            withMutation(keyPath: \.scrollbackLines) { scrollbackLinesStorage = Self.clamp(newValue, to: Self.scrollbackRange) }
            defaults.set(scrollbackLinesStorage, forKey: Key.scrollback)
        }
    }
    @ObservationIgnored private var scrollbackLinesStorage: Int
    public var restoreForwardsAtLaunch: Bool { didSet { defaults.set(restoreForwardsAtLaunch, forKey: Key.restoreForwards) } }
    public var aiEnabled: Bool { didSet { defaults.set(aiEnabled, forKey: Key.aiEnabled) } }
    public var aiPort: Int {
        get { access(keyPath: \.aiPort); return aiPortStorage }
        set {
            withMutation(keyPath: \.aiPort) { aiPortStorage = Self.clamp(newValue, to: Self.aiPortRange) }
            defaults.set(aiPortStorage, forKey: Key.aiPort)
        }
    }
    @ObservationIgnored private var aiPortStorage: Int
    public var aiConfirmation: AICommandConfirmation { didSet { defaults.set(aiConfirmation.rawValue, forKey: Key.aiConfirmation) } }
    public var aiCloseBehavior: AICloseBehavior { didSet { defaults.set(aiCloseBehavior.rawValue, forKey: Key.aiCloseBehavior) } }
    /// Whether agent sessions show a watch tab on hosts that follow the default.
    public var aiShowsTabs: Bool { didSet { defaults.set(aiShowsTabs, forKey: Key.aiShowsTabs) } }
    public var homeLayout: CollectionLayout { didSet { defaults.set(homeLayout.rawValue, forKey: Key.homeLayout) } }
    public var hostSort: HostSortOrder { didSet { defaults.set(hostSort.rawValue, forKey: Key.hostSort) } }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        language = defaults.string(forKey: Key.language).flatMap(AppLanguage.init(rawValue:)) ?? .system
        accent = defaults.string(forKey: Key.accent).flatMap(PrismAccent.init(rawValue:)) ?? .violet
        disconnectOnLock = defaults.object(forKey: Key.disconnectOnLock) as? Bool ?? false
        defaultPalette = (defaults.object(forKey: Key.defaultPalette) as? Int).flatMap(TerminalPaletteChoice.init(rawValue:)) ?? .automatic
        let family = defaults.string(forKey: Key.fontFamily)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        fontFamily = family.isEmpty ? Self.defaultFontFamily : family
        fontSizeStorage = Self.clamp(defaults.object(forKey: Key.fontSize) as? Double ?? AppSettingsLimits.defaultFontSize, to: Self.fontSizeRange)
        cursorBlink = defaults.object(forKey: Key.cursorBlink) as? Bool ?? true
        clipboardWritePolicy = defaults.string(forKey: Key.clipboardWrite).flatMap(ClipboardWritePolicy.init(rawValue:)) ?? .ask
        confirmPaste = defaults.object(forKey: Key.confirmPaste) as? Bool ?? true
        scrollbackLinesStorage = Self.clamp(defaults.object(forKey: Key.scrollback) as? Int ?? AppSettingsLimits.defaultScrollbackLines, to: Self.scrollbackRange)
        restoreForwardsAtLaunch = defaults.object(forKey: Key.restoreForwards) as? Bool ?? true
        aiEnabled = defaults.object(forKey: Key.aiEnabled) as? Bool ?? false
        aiPortStorage = Self.clamp(defaults.object(forKey: Key.aiPort) as? Int ?? Self.defaultAIPort, to: Self.aiPortRange)
        aiConfirmation = defaults.string(forKey: Key.aiConfirmation).flatMap(AICommandConfirmation.init(rawValue:)) ?? .confirmEach
        aiCloseBehavior = defaults.string(forKey: Key.aiCloseBehavior).flatMap(AICloseBehavior.init(rawValue:)) ?? .ask
        aiShowsTabs = defaults.object(forKey: Key.aiShowsTabs) as? Bool ?? true
        homeLayout = defaults.string(forKey: Key.homeLayout).flatMap(CollectionLayout.init(rawValue:)) ?? .grid
        hostSort = defaults.string(forKey: Key.hostSort).flatMap(HostSortOrder.init(rawValue:)) ?? .manual
    }

    public var localizer: Localizer { Localizer(language: language) }

    private static func clamp<T: Comparable>(_ value: T, to range: ClosedRange<T>) -> T {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
