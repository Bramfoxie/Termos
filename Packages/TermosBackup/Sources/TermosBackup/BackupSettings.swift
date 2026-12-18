import Foundation

public struct BackupSettings: Codable, Sendable, Equatable {
    public var language = "system"
    public var disconnectOnLock = false
    public var defaultPalette = 0
    public var fontFamily = "SF Mono"
    public var fontSize = 13.0
    public var cursorBlink = true
    public var clipboardWritePolicy = "ask"
    public var confirmPaste = true
    public var scrollbackLines = 10_000
    public var restoreForwardsAtLaunch = true
    public var aiEnabled = false
    public var aiPort = 51_837
    public var aiConfirmation = "confirmEach"
    public var aiCloseBehavior = "ask"
    public var aiShowsTabs = true
    public var homeLayout = "grid"
    public var hostSort = "manual"

    public init() {}

    var isValid: Bool {
        ["system", "en", "ru"].contains(language)
            && (0...2).contains(defaultPalette)
            && !fontFamily.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (8...32).contains(fontSize)
            && ["ask", "allow", "deny"].contains(clipboardWritePolicy)
            && (1_000...100_000).contains(scrollbackLines)
            && (1_024...65_535).contains(aiPort)
            && ["confirmEach", "autoRun"].contains(aiConfirmation)
            && ["ask", "keepAlive", "disconnect"].contains(aiCloseBehavior)
            && ["grid", "list"].contains(homeLayout)
            && ["manual", "name", "address", "lastConnected"].contains(hostSort)
    }
}
