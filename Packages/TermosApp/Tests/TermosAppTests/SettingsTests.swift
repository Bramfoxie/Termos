import Foundation
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Settings", .removesDefaultsSuites)
struct SettingsTests {
    @Test func defaultsOnFirstLaunch() {
        let settings = AppSettings(defaults: makeDefaults())
        #expect(settings.language == .system)
        #expect(settings.accent == .violet)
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
        settings.accent = .system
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
        #expect(reloaded.accent == .system)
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
        #expect(settings.fontSize == 8)
        settings.fontSize = 300
        #expect(settings.fontSize == 32)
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
        defaults.set("unknown", forKey: AppSettings.Key.accent)
        defaults.set(12, forKey: "termos.ai.port")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.scrollbackLines == 1_000)
        #expect(settings.fontSize == 32)
        #expect(settings.language == .system)
        #expect(settings.accent == .violet)
        #expect(settings.aiPort == 1_024)
    }

    @Test func launchOptionsParse() {
        let options = debugOptions([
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
        #expect(debugOptions(["Termos", "--termos-store-directory=/tmp/x"]).storeMode == .directory(URL(fileURLWithPath: "/tmp/x", isDirectory: true)))
        #expect(debugOptions(["Termos"]).storeMode == .persistent)
        #expect(debugOptions(["Termos", "--termos-screen=nonsense"]).screen == nil)
        let ai = debugOptions(["Termos", "--termos-ai-port=51900", "--termos-ai-token=abc"])
        #expect(ai.aiPort == 51900 && ai.aiToken == "abc")
    }

    @Test(arguments: ["--termos-sample-data", "--termos-temporary-store", "--termos-seed-file=/tmp/seed.json"])
    func isolatedRunsPostNoNotifications(argument: String) {
        let launch = LaunchOptions(arguments: [argument], configuration: .debug)
        #expect(AppEnvironment.transferNotifier(for: launch) is SilentTransferNotifier)
        #expect(AppEnvironment.transferNotifier(for: LaunchOptions()) is SystemTransferNotifier)
    }

    @Test func releaseBuildReadsOnlyPresentationOptions() {
        let arguments = [
            "Termos", "--termos-sample-data", "--termos-temporary-store", "--termos-store-directory=/tmp/x",
            "--termos-seed-file=/tmp/seed.json", "--termos-ai-port=51900", "--termos-ai-token=abc",
            "--termos-open=web,db", "--termos-files", "--termos-hide-sidebar", "--termos-screen=ai", "--termos-quick-connect=root@10.0.0.1",
            "--termos-upload=web|/etc/passwd|/tmp", "--termos-download=web|/etc/shadow|/tmp",
            "--termos-language=ru", "--termos-appearance=dark", "--termos-window-size=1400x900",
        ]
        let release = LaunchOptions(arguments: arguments, configuration: .release)
        var expected = LaunchOptions()
        expected.language = .russian
        expected.appearance = .dark
        expected.windowSize = CGSize(width: 1400, height: 900)
        #expect(release == expected)
        #expect(release.storeMode == .persistent && release.aiToken == nil && release.seedFile == nil)

        let debug = LaunchOptions(arguments: arguments, configuration: .debug)
        #expect(debug.seedFile != nil && debug.aiToken == "abc" && debug.openHosts == ["web", "db"])
        #expect(debug.showsFiles && debug.hidesSidebar && debug.transfers.count == 2 && debug.screen == .aiAccess)
    }

    @Test func seedFileNeverReachesAPersistentStore() {
        let seeded = debugOptions(["Termos", "--termos-store-directory=/tmp/x", "--termos-seed-file=/tmp/seed.json"])
        #expect(seeded.storeMode == .temporary)
        #expect(seeded.isIsolated)
        let reordered = debugOptions(["Termos", "--termos-seed-file=/tmp/seed.json", "--termos-store-directory=/tmp/x"])
        #expect(reordered.storeMode == .temporary)
        let sample = debugOptions(["Termos", "--termos-sample-data", "--termos-seed-file=/tmp/seed.json"])
        #expect(sample.storeMode == .sample)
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

    @Test func systemVersionIsTheSameInEveryLanguage() {
        let version = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)
        #expect(SystemVersion.text(version, build: "26B131") == "27.2.1 (26B131)")
        #expect(SystemVersion.text(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0), build: "26A100") == "27.0 (26A100)")
        #expect(SystemVersion.text(version, build: nil) == "27.2.1")
        for language in [AppLanguage.english, .russian] {
            let text = Localizer(language: language)(.aboutSystem, SystemVersion.text(version, build: "26B131"))
            #expect(text == "macOS 27.2.1 (26B131)")
        }
        #expect(SystemVersion.buildNumber()?.isEmpty == false)
    }
}

private func debugOptions(_ arguments: [String]) -> LaunchOptions {
    LaunchOptions(arguments: arguments, configuration: .debug)
}
