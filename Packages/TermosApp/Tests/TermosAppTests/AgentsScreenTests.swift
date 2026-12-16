import Foundation
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Agents screen", .removesDefaultsSuites)
struct AgentsScreenTests {
    @Test func theSettingsButtonOpensTheAIAccessPane() async throws {
        let environment = try await makeEnvironment()
        var paneWhenOpened: SettingsPane?
        AgentsScreenModel(environment: environment).openSettings {
            paneWhenOpened = environment.settingsNavigation.pane
        }
        #expect(paneWhenOpened == .aiAccess)
    }

    @Test func aStoredSidebarSelectionOfTheScreenStillDecodes() throws {
        let stored = Data(#"{"aiAccess":{}}"#.utf8)
        #expect(try JSONDecoder().decode(SidebarItem.self, from: stored) == .aiAccess)
    }

    @Test(arguments: [AppLanguage.english, .russian])
    func theScreenAndTheSettingsPaneHaveDifferentNames(language: AppLanguage) {
        let l = Localizer(language: language)
        #expect(l(.sidebarAgents) != l(.settingsAIAccess))
        for note in [l(.agentCloseMessage), l(.agentTabHideNote)] {
            #expect(note.contains(l(.sidebarAgents)), "\(note)")
        }
    }

    @Test func accessThatIsOffShowsThatEvenWithALog() async throws {
        let environment = try await makeEnvironment()
        let model = AgentsScreenModel(environment: environment)
        #expect(model.state == .off)
        environment.aiAccess.activity.append(entry())
        #expect(model.state == .off)
    }

    @Test func accessThatIsOnWaitsUntilSomethingHappens() async throws {
        let environment = try await makeEnvironment()
        environment.settings.aiEnabled = true
        let model = AgentsScreenModel(environment: environment)
        #expect(model.state == .waiting)
        environment.aiAccess.activity.append(entry())
        #expect(model.state == .activity)
        environment.aiAccess.activity.clear()
        #expect(model.state == .waiting)
    }

    @Test func aPortTakenByAnotherAppShowsTheFailure() async throws {
        let environment = try await makeEnvironment()
        let holder = try PortHolder()
        defer { holder.close() }
        environment.settings.aiEnabled = true
        await environment.aiAccess.configurationChanged(enabled: true, port: holder.port)
        #expect(AgentsScreenModel(environment: environment).state == .serverFailed(.portInUse(holder.port)))
        await environment.aiAccess.configurationChanged(enabled: false, port: holder.port)
    }

    private func entry() -> AIActivityEntry {
        AIActivityEntry(
            date: Date(), action: .command, hostID: nil, hostLabel: "api-eu-1", detail: "uptime",
            result: .succeeded, duration: .milliseconds(20))
    }
}
