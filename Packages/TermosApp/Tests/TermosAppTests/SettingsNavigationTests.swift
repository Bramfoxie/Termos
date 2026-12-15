import AppKit
import SwiftUI
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Settings navigation", .removesDefaultsSuites)
struct SettingsNavigationTests {
    @Test func openChoosesThePaneBeforeTheWindowOpens() {
        let navigation = SettingsNavigation()
        navigation.pane = .security
        var paneWhenOpened: SettingsPane?
        navigation.open(.about) { paneWhenOpened = navigation.pane }
        #expect(paneWhenOpened == .about)
        #expect(navigation.pane == .about)
    }

    @Test func onlyAboutWorksWithoutTheStore() {
        let unavailable = RecordStorageStatus.openFailed(nil)
        for pane in SettingsPane.allCases {
            #expect(SettingsNavigation.showsStoreProblem(for: pane, status: unavailable) == (pane != .about))
            #expect(!SettingsNavigation.showsStoreProblem(for: pane, status: .temporary))
        }
    }

    @Test func anOpenWindowSwitchesToTheChosenPane() async throws {
        let environment = try await makeEnvironment()
        let window = settingsWindow(environment)
        defer { window.close() }
        environment.settingsNavigation.pane = .security
        #expect(await settle { window.title == "Security" })
        environment.settingsNavigation.open(.about) {}
        #expect(await settle { window.title == "About" })
    }

    @Test func aboutShowsWhileTheStoreIsUnavailable() async throws {
        let environment = AppEnvironment(
            container: try makeStoreContainer(inMemory: true), secretStore: InMemorySecretStore(),
            tokenStore: InMemorySecretStore(), secretStatus: .keychain,
            recordStatus: .openFailed(nil), defaults: makeDefaults())
        environment.settingsNavigation.open(.about) {}
        let window = settingsWindow(environment)
        defer { window.close() }
        #expect(await settle { window.title == "About" })
    }

    private func settingsWindow(_ environment: AppEnvironment) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 940, height: 680),
            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SettingsWindow(environment: environment)
            .environment(\.localizer, Localizer(language: .english)))
        host.sceneBridgingOptions = [.title]
        window.contentView = host
        return window
    }
}
