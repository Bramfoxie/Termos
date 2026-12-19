import Foundation

/// The interface language picked in settings.
public enum AppLanguage: String, CaseIterable, Sendable, Codable, Identifiable {
    case system
    case english = "en"
    case russian = "ru"

    public var id: String { rawValue }
}

public enum TerminalPaletteChoice: Int, CaseIterable, Sendable, Codable, Identifiable {
    /// Prism Night in dark appearance, Prism Day in light.
    case automatic = 0
    case night = 1
    case day = 2

    public var id: Int { rawValue }

    /// The identifier a host stores for this choice.
    public var identifier: String {
        switch self {
        case .automatic: "automatic"
        case .night: "night"
        case .day: "day"
        }
    }

    public init?(identifier: String) {
        guard let choice = Self.allCases.first(where: { $0.identifier == identifier }) else { return nil }
        self = choice
    }
}

public enum ClipboardWritePolicy: String, CaseIterable, Sendable, Codable, Identifiable {
    case ask
    case allow
    case deny

    public var id: String { rawValue }
}

public enum AICommandConfirmation: String, CaseIterable, Sendable, Codable, Identifiable {
    case confirmEach
    case autoRun

    public var id: String { rawValue }
}

public enum AICloseBehavior: String, CaseIterable, Sendable, Codable, Identifiable {
    case ask
    case keepAlive
    case disconnect

    public var id: String { rawValue }
}

public enum CollectionLayout: String, CaseIterable, Sendable, Codable, Identifiable {
    case grid
    case list

    public var id: String { rawValue }
}

public enum HostSortOrder: String, CaseIterable, Sendable, Codable, Identifiable {
    case manual
    case name
    case address
    case lastConnected

    public var id: String { rawValue }
}

/// Ranges and defaults shared by the settings store and the backup format.
public enum AppSettingsLimits {
    public static let fontSizeRange: ClosedRange<Double> = 8...32
    public static let scrollbackRange: ClosedRange<Int> = 1_000...100_000
    public static let aiPortRange: ClosedRange<Int> = 1_024...65_535
    public static let defaultAIPort = 51_837
    public static let defaultFontFamily = "SF Mono"
    public static let defaultFontSize = 13.0
    public static let defaultScrollbackLines = 10_000
}
