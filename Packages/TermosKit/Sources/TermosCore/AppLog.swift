import os

public enum AppLogCategory: String, Sendable, CaseIterable {
    case app
    case ssh
    case terminal
    case store
    case ai
    case ui
}

// Values interpolated into a message stay private unless marked public.
public struct AppLog: Sendable {
    public static let subsystem = "com.termos.app"

    public let logger: Logger

    public init(category: AppLogCategory) {
        logger = Logger(subsystem: Self.subsystem, category: category.rawValue)
    }
}
