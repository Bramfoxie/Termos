import Foundation
import Testing

@testable import TermosApp

@MainActor
@Suite("Settings", .removesDefaultsSuites)
struct SettingsTests {
    @Test func defaultsOnFirstLaunch() {
        let settings = AppSettings(defaults: makeDefaults())
        #expect(settings.language == .system)
        #expect(settings.fontFamily == "SF Mono")
        #expect(settings.fontSize == 13)
        #expect(settings.scrollbackLines == 10_000)
        #expect(settings.aiPort == AppSettings.defaultAIPort)
        #expect(settings.aiEnabled == false)
        #expect(settings.clipboardWritePolicy == .ask)
        #expect(settings.homeLayout == .grid)
    }

    @Test func valuesPersistAcrossInstances() {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.language = .russian
        settings.disconnectOnLock = true
        settings.defaultPalette = .day
        settings.fontFamily = "Menlo"
        settings.fontSize = 15
        settings.cursorBlink = false
        settings.clipboardWritePolicy = .deny
        settings.confirmPaste = false
        settings.scrollbackLines = 50_000
        settings.restoreForwardsAtLaunch = true
        settings.aiEnabled = true
        settings.aiPort = 40_000
        settings.aiConfirmation = .autoRun
        settings.aiCloseBehavior = .disconnect
        settings.homeLayout = .list
        settings.hostSort = .name

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.language == .russian)
        #expect(reloaded.disconnectOnLock)
        #expect(reloaded.defaultPalette == .day)
        #expect(reloaded.fontFamily == "Menlo")
        #expect(reloaded.fontSize == 15)
        #expect(!reloaded.cursorBlink)
        #expect(reloaded.clipboardWritePolicy == .deny)
        #expect(!reloaded.confirmPaste)
        #expect(reloaded.scrollbackLines == 50_000)
        #expect(reloaded.restoreForwardsAtLaunch)
        #expect(reloaded.aiEnabled)
        #expect(reloaded.aiPort == 40_000)
        #expect(reloaded.aiConfirmation == .autoRun)
        #expect(reloaded.aiCloseBehavior == .disconnect)
        #expect(reloaded.homeLayout == .list)
        #expect(reloaded.hostSort == .name)
        #expect(reloaded.localizer.languageCode == "ru")
    }

    @Test func rangesAreClamped() {
        let settings = AppSettings(defaults: makeDefaults())
        settings.scrollbackLines = 10
        #expect(settings.scrollbackLines == 1_000)
        settings.scrollbackLines = 5_000_000
        #expect(settings.scrollbackLines == 100_000)
        settings.fontSize = 2
        #expect(settings.fontSize == 9)
        settings.fontSize = 300
        #expect(settings.fontSize == 24)
        settings.aiPort = 80
        #expect(settings.aiPort == 1_024)
        settings.aiPort = 70_000
        #expect(settings.aiPort == 65_535)
    }

    @Test func handEditedValuesAreClampedOnLoad() {
        let defaults = makeDefaults()
        defaults.set(7, forKey: "termos.terminal.scrollbackLines")
        defaults.set(99.0, forKey: "termos.terminal.fontSize")
        defaults.set("klingon", forKey: "termos.language")
        defaults.set(12, forKey: "termos.ai.port")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.scrollbackLines == 1_000)
        #expect(settings.fontSize == 24)
        #expect(settings.language == .system)
        #expect(settings.aiPort == 1_024)
    }

    @Test func decorationsPersistAndPrune() {
        let defaults = makeDefaults()
        let decorations = RecordDecorations(defaults: defaults)
        let host = UUID(), other = UUID(), folder = UUID()
        decorations.setSymbol(.os(.ubuntu), forHost: host)
        decorations.setPinned(true, host: host)
        decorations.setPinned(true, host: other)
        decorations.setAIPolicy(.autoRun, forHost: host)
        decorations.setColor(.teal, forFolder: folder)
        decorations.movePinned(other, before: host)

        let reloaded = RecordDecorations(defaults: defaults)
        #expect(reloaded.symbol(forHost: host) == .os(.ubuntu))
        #expect(reloaded.pinnedHosts == [other, host])
        #expect(reloaded.aiPolicy(forHost: host) == .autoRun)
        #expect(reloaded.color(forFolder: folder) == .teal)

        reloaded.prune(hosts: [host], folders: [])
        #expect(reloaded.pinnedHosts == [host])
        #expect(reloaded.color(forFolder: folder) == nil)
        #expect(reloaded.symbol(forHost: host) == .os(.ubuntu))
    }

    @Test func launchOptionsParse() {
        let options = LaunchOptions(arguments: [
            "Termos", "--termos-sample-data", "--termos-screen=host-editor",
            "--termos-language=ru", "--termos-appearance=dark", "--termos-window-size=1400x900",
            "--termos-quick-connect=deploy@10.0.4",
        ])
        #expect(options.storeMode == .sample)
        #expect(options.isIsolated)
        #expect(options.screen == .hostEditor)
        #expect(options.language == .russian)
        #expect(options.appearance == .dark)
        #expect(options.windowSize == CGSize(width: 1400, height: 900))
        #expect(options.quickConnectText == "deploy@10.0.4")
        #expect(LaunchOptions(arguments: ["Termos", "--termos-store-directory=/tmp/x"]).storeMode == .directory(URL(fileURLWithPath: "/tmp/x", isDirectory: true)))
        #expect(LaunchOptions(arguments: ["Termos"]).storeMode == .persistent)
        #expect(LaunchOptions(arguments: ["Termos", "--termos-screen=nonsense"]).screen == nil)
    }

    @Test func storeDirectoryKeepsPreferencesInside() throws {
        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = AppEnvironment.directoryDefaults(directory)
        let settings = AppSettings(defaults: defaults)
        settings.fontSize = 15
        defaults.synchronize()
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("Preferences.plist").path))
        #expect(AppSettings(defaults: AppEnvironment.directoryDefaults(directory)).fontSize == 15)
        defaults.removePersistentDomain(forName: directory.appendingPathComponent("Preferences").path)
    }
}
