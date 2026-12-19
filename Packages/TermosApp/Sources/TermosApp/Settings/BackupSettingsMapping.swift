import TermosBackup
import TermosDesign
import TermosStore

extension AppSettings {
    var backupSettings: BackupSettings {
        var backup = BackupSettings()
        backup.language = language.rawValue
        backup.accent = accent.rawValue
        backup.disconnectOnLock = disconnectOnLock
        backup.defaultPalette = defaultPalette.rawValue
        backup.fontFamily = fontFamily
        backup.fontSize = fontSize
        backup.cursorBlink = cursorBlink
        backup.clipboardWritePolicy = clipboardWritePolicy.rawValue
        backup.confirmPaste = confirmPaste
        backup.scrollbackLines = scrollbackLines
        backup.restoreForwardsAtLaunch = restoreForwardsAtLaunch
        backup.aiEnabled = aiEnabled
        backup.aiPort = aiPort
        backup.aiConfirmation = aiConfirmation.rawValue
        backup.aiCloseBehavior = aiCloseBehavior.rawValue
        backup.aiShowsTabs = aiShowsTabs
        backup.homeLayout = homeLayout.rawValue
        backup.hostSort = hostSort.rawValue
        return backup
    }

    func restoreBackupSettings(_ backup: BackupSettings) {
        language = AppLanguage(rawValue: backup.language) ?? language
        accent = PrismAccent(rawValue: backup.accent) ?? accent
        disconnectOnLock = backup.disconnectOnLock
        defaultPalette = TerminalPaletteChoice(rawValue: backup.defaultPalette) ?? defaultPalette
        fontFamily = backup.fontFamily
        fontSize = backup.fontSize
        cursorBlink = backup.cursorBlink
        clipboardWritePolicy = ClipboardWritePolicy(rawValue: backup.clipboardWritePolicy) ?? clipboardWritePolicy
        confirmPaste = backup.confirmPaste
        scrollbackLines = backup.scrollbackLines
        restoreForwardsAtLaunch = backup.restoreForwardsAtLaunch
        // The enabled state grants AI access on this Mac.
        aiPort = backup.aiPort
        aiConfirmation = AICommandConfirmation(rawValue: backup.aiConfirmation) ?? aiConfirmation
        aiCloseBehavior = AICloseBehavior(rawValue: backup.aiCloseBehavior) ?? aiCloseBehavior
        aiShowsTabs = backup.aiShowsTabs
        homeLayout = CollectionLayout(rawValue: backup.homeLayout) ?? homeLayout
        hostSort = HostSortOrder(rawValue: backup.hostSort) ?? hostSort
    }
}
