import Foundation
import Testing

import TermosStore

@testable import TermosApp

@Suite("Localization")
struct LocalizationTests {
    private static let languages = ["en", "ru"]
    private static let pluralForms = ["en": ["one", "other"], "ru": ["one", "few", "many", "other"]]

    private func catalog() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/TermosApp/Resources/Localizable.xcstrings")
        let data = try Data(contentsOf: url)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(json["strings"] as? [String: Any])
    }

    /// Every value of a key in one language: a single string or each plural form.
    private func values(of entry: Any, language: String) -> [String: String]? {
        guard let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any],
              let unit = localizations[language] as? [String: Any] else { return nil }
        if let string = (unit["stringUnit"] as? [String: Any])?["value"] as? String {
            return ["": string]
        }
        guard let plural = (unit["variations"] as? [String: Any])?["plural"] as? [String: Any] else { return nil }
        var result: [String: String] = [:]
        for (form, value) in plural {
            if let string = ((value as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String {
                result[form] = string
            }
        }
        return result
    }

    @Test func everyKeyHasEveryLanguage() throws {
        let strings = try catalog()
        for key in L10n.allCases {
            let entry = try #require(strings[key.rawValue], "\(key.rawValue) is missing from the catalog")
            for language in Self.languages {
                let found = values(of: entry, language: language)
                #expect(found?.isEmpty == false, "\(key.rawValue) has no \(language) value")
                for value in found?.values ?? [:].values {
                    #expect(!value.trimmingCharacters(in: .whitespaces).isEmpty, "\(key.rawValue) is empty in \(language)")
                }
            }
        }
    }

    @Test func pluralKeysHaveEveryForm() throws {
        let strings = try catalog()
        for (key, entry) in strings {
            guard let english = values(of: entry, language: "en"), english[""] == nil else { continue }
            for language in Self.languages {
                let forms = Set(values(of: entry, language: language)?.keys.map { $0 } ?? [])
                #expect(forms == Set(Self.pluralForms[language]!), "\(key) lacks plural forms in \(language): \(forms)")
            }
        }
    }

    @Test func catalogHoldsNoUnknownKeys() throws {
        let known = Set(L10n.allCases.map(\.rawValue))
        let stale = Set(try catalog().keys).subtracting(known)
        #expect(stale.isEmpty, "Keys without an L10n case: \(stale.sorted())")
    }

    @Test func formatArgumentsMatchAcrossLanguages() throws {
        let strings = try catalog()
        let specifier = /%(\d+\$)?(lld|@)/
        for (key, entry) in strings {
            let english = Set((values(of: entry, language: "en") ?? [:]).values.flatMap { $0.matches(of: specifier).map { String($0.output.2) } })
            let russian = Set((values(of: entry, language: "ru") ?? [:]).values.flatMap { $0.matches(of: specifier).map { String($0.output.2) } })
            #expect(english == russian, "\(key) uses \(english) in English and \(russian) in Russian")
        }
    }

    @Test(arguments: [AppLanguage.english, .russian])
    func compiledBundleTranslatesEveryKey(language: AppLanguage) {
        let localizer = Localizer(language: language)
        for key in L10n.allCases {
            #expect(localizer.hasTranslation(key), "\(key.rawValue) is not compiled for \(language)")
        }
    }

    @Test func russianPluralsPickTheRightForm() {
        let l = Localizer(language: .russian)
        #expect(l(.hostsCount, 1) == "1 хост")
        #expect(l(.hostsCount, 2) == "2 хоста")
        #expect(l(.hostsCount, 5) == "5 хостов")
        #expect(l(.hostsCount, 11) == "11 хостов")
        #expect(l(.hostsCount, 21) == "21 хост")
        #expect(l(.hostsCount, 24) == "24 хоста")
        #expect(l(.securitySeconds, 90) == "90 секунд")
        #expect(l(.securitySeconds, 30) == "30 секунд")
        #expect(l(.securitySeconds, 1) == "1 секунду")
    }

    @Test func englishPluralsPickTheRightForm() {
        let l = Localizer(language: .english)
        #expect(l(.hostsCount, 1) == "1 host")
        #expect(l(.hostsCount, 3) == "3 hosts")
        #expect(l(.forwardMoreRules, 1) == "+1 rule")
    }

    @Test func languagesDiffer() {
        #expect(Localizer(language: .english)(.sidebarHome) == "Home")
        #expect(Localizer(language: .russian)(.sidebarHome) == "Главная")
    }

    @Test func systemLanguageFollowsPreferences() {
        #expect(Localizer(language: .system, preferredLanguages: ["ru-RU", "en"]).languageCode == "ru")
        #expect(Localizer(language: .system, preferredLanguages: ["de-DE", "en-US"]).languageCode == "en")
        #expect(Localizer(language: .system, preferredLanguages: ["fr"]).languageCode == "en")
    }

    @MainActor
    @Test(arguments: [AppLanguage.english, .russian])
    func theDefaultNotesNameTheChoicesAsTheControlsDo(language: AppLanguage) {
        let l = Localizer(language: language)
        let note = AIPresentation.defaultConfirmationNote(localizer: l)
        for name in [l(.aiPolicyDefault), l(.aiPolicyConfirm), l(.aiPolicyAutoRun)] {
            #expect(note.contains(name), "\(name) in \(note)")
        }
        let tabNote = AIPresentation.defaultTabNote(showsTabs: true, localizer: l)
        for name in [l(.aiPolicyDefault), l(.agentTabShow), l(.agentTabHide)] {
            #expect(tabNote.contains(name), "\(name) in \(tabNote)")
        }
        let following = AIPresentation.hostConfirmationNote(.followDefault, default: .autoRun, localizer: l)
        #expect(following == l(.aiPolicyFromSettings, l(.aiPolicyAutoRunNote)))
        let own = AIPresentation.hostConfirmationNote(.alwaysConfirm, default: .autoRun, localizer: l)
        #expect(own == l(.aiPolicyConfirmNote))
    }

    @Test func agentChoicesHaveOneNameEverywhere() {
        let ru = Localizer(language: .russian)
        #expect([ru(.aiPolicyDefault), ru(.aiPolicyConfirm), ru(.aiPolicyAutoRun)] == ["По умолчанию", "Спрашивать", "Автозапуск"])
        #expect([ru(.aiPolicyDefault), ru(.agentTabShow), ru(.agentTabHide)] == ["По умолчанию", "Показывать", "Скрывать"])
        let en = Localizer(language: .english)
        #expect([en(.aiPolicyDefault), en(.aiPolicyConfirm), en(.aiPolicyAutoRun)] == ["Default", "Ask each time", "Auto run"])
        #expect([en(.agentTabShow), en(.agentTabHide)] == ["Show", "Hide"])
    }

    @Test func storeErrorsHaveMessages() {
        let l = Localizer(language: .russian)
        #expect(l(StoreError.emptyLabel) == "Введите название.")
        #expect(l.message(for: CocoaError(.fileNoSuchFile)) == l(.errorUnexpected))
    }
}
