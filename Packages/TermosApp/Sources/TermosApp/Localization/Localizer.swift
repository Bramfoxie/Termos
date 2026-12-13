import Foundation
import TermosStore
import SwiftUI

/// The interface language picked in settings.
public enum AppLanguage: String, CaseIterable, Sendable, Codable, Identifiable {
    case system
    case english = "en"
    case russian = "ru"

    public var id: String { rawValue }

    static let supportedCodes = ["en", "ru"]

    /// The language code that `system` resolves to for the given preference list.
    func resolvedCode(preferredLanguages: [String]) -> String {
        switch self {
        case .english: return "en"
        case .russian: return "ru"
        case .system:
            let match = Bundle.preferredLocalizations(from: Self.supportedCodes, forPreferences: preferredLanguages)
            return match.first.flatMap { Self.supportedCodes.contains($0) ? $0 : nil } ?? "en"
        }
    }
}

/// Looks up interface strings in one language of the String Catalog.
///
/// The language is fixed per value, so a language switch replaces the localizer in the
/// environment and every view that reads it renders again.
public struct Localizer: Sendable, Equatable {
    public let languageCode: String
    public let locale: Locale
    private let bundle: Bundle

    public init(language: AppLanguage, preferredLanguages: [String] = Locale.preferredLanguages) {
        let code = language.resolvedCode(preferredLanguages: preferredLanguages)
        languageCode = code
        locale = Locale(identifier: code)
        bundle = Self.bundle(for: code)
    }

    public static func == (lhs: Localizer, rhs: Localizer) -> Bool {
        lhs.languageCode == rhs.languageCode
    }

    public func callAsFunction(_ key: L10n) -> String {
        bundle.localizedString(forKey: key.rawValue, value: nil, table: nil)
    }

    /// A string with format arguments; plural keys pick their form from the first integer.
    public func callAsFunction(_ key: L10n, _ arguments: any CVarArg...) -> String {
        let format = bundle.localizedString(forKey: key.rawValue, value: nil, table: nil)
        return String(format: format, locale: locale, arguments: arguments)
    }

    public func callAsFunction(_ error: StoreError) -> String {
        self(error.l10n)
    }

    /// The localized message of a store error, or a generic message for any other error.
    public func message(for error: any Error) -> String {
        if let error = error as? StoreErrorMessage {
            return self(error.l10n)
        }
        return self(.errorUnexpected)
    }

    /// True when `key` has a translation in this language, used by tests.
    func hasTranslation(_ key: L10n) -> Bool {
        let missing = "\u{0}missing"
        return bundle.localizedString(forKey: key.rawValue, value: missing, table: nil) != missing
    }

    private static func bundle(for code: String) -> Bundle {
        if let path = Bundle.module.path(forResource: code, ofType: "lproj"), let bundle = Bundle(path: path) {
            return bundle
        }
        return Bundle.module
    }
}

extension EnvironmentValues {
    @Entry public var localizer = Localizer(language: .english)
}
