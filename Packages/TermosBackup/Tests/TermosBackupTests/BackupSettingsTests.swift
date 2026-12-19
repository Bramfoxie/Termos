import Foundation
import Testing
import TermosStore

@testable import TermosBackup

@Test func backupSettingsDefaultsComeFromTheAppSettingsValues() {
    let settings = BackupSettings()
    #expect(settings.language == AppLanguage.system.rawValue)
    #expect(settings.defaultPalette == TerminalPaletteChoice.automatic.rawValue)
    #expect(settings.fontFamily == AppSettingsLimits.defaultFontFamily)
    #expect(settings.fontSize == AppSettingsLimits.defaultFontSize)
    #expect(settings.clipboardWritePolicy == ClipboardWritePolicy.ask.rawValue)
    #expect(settings.scrollbackLines == AppSettingsLimits.defaultScrollbackLines)
    #expect(settings.aiPort == AppSettingsLimits.defaultAIPort)
    #expect(settings.aiConfirmation == AICommandConfirmation.confirmEach.rawValue)
    #expect(settings.aiCloseBehavior == AICloseBehavior.ask.rawValue)
    #expect(settings.homeLayout == CollectionLayout.grid.rawValue)
    #expect(settings.hostSort == HostSortOrder.manual.rawValue)
    #expect(settings.isValid)
}

@Test func backupSettingsAcceptEveryValueTheAppCanHold() {
    for language in AppLanguage.allCases {
        var settings = BackupSettings()
        settings.language = language.rawValue
        #expect(settings.isValid)
    }
    for palette in TerminalPaletteChoice.allCases {
        var settings = BackupSettings()
        settings.defaultPalette = palette.rawValue
        #expect(settings.isValid)
    }
    for policy in ClipboardWritePolicy.allCases {
        var settings = BackupSettings()
        settings.clipboardWritePolicy = policy.rawValue
        #expect(settings.isValid)
    }
    for confirmation in AICommandConfirmation.allCases {
        var settings = BackupSettings()
        settings.aiConfirmation = confirmation.rawValue
        #expect(settings.isValid)
    }
    for behavior in AICloseBehavior.allCases {
        var settings = BackupSettings()
        settings.aiCloseBehavior = behavior.rawValue
        #expect(settings.isValid)
    }
    for layout in CollectionLayout.allCases {
        var settings = BackupSettings()
        settings.homeLayout = layout.rawValue
        #expect(settings.isValid)
    }
    for sort in HostSortOrder.allCases {
        var settings = BackupSettings()
        settings.hostSort = sort.rawValue
        #expect(settings.isValid)
    }
}

@Test func backupSettingsRejectValuesOutsideTheAppSettingsLimits() {
    var settings = BackupSettings()
    settings.fontSize = AppSettingsLimits.fontSizeRange.lowerBound
    #expect(settings.isValid)
    settings.fontSize = AppSettingsLimits.fontSizeRange.upperBound
    #expect(settings.isValid)
    settings.fontSize = AppSettingsLimits.fontSizeRange.lowerBound - 1
    #expect(!settings.isValid)
    settings.fontSize = AppSettingsLimits.fontSizeRange.upperBound + 1
    #expect(!settings.isValid)

    settings = BackupSettings()
    settings.scrollbackLines = AppSettingsLimits.scrollbackRange.lowerBound
    #expect(settings.isValid)
    settings.scrollbackLines = AppSettingsLimits.scrollbackRange.upperBound
    #expect(settings.isValid)
    settings.scrollbackLines = AppSettingsLimits.scrollbackRange.lowerBound - 1
    #expect(!settings.isValid)
    settings.scrollbackLines = AppSettingsLimits.scrollbackRange.upperBound + 1
    #expect(!settings.isValid)

    settings = BackupSettings()
    settings.aiPort = AppSettingsLimits.aiPortRange.lowerBound
    #expect(settings.isValid)
    settings.aiPort = AppSettingsLimits.aiPortRange.upperBound
    #expect(settings.isValid)
    settings.aiPort = AppSettingsLimits.aiPortRange.lowerBound - 1
    #expect(!settings.isValid)
    settings.aiPort = AppSettingsLimits.aiPortRange.upperBound + 1
    #expect(!settings.isValid)

    settings = BackupSettings()
    settings.language = "de"
    #expect(!settings.isValid)
    settings = BackupSettings()
    settings.defaultPalette = 3
    #expect(!settings.isValid)
}
