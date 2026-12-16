import Foundation

/// What the agents screen shows. It holds status only: agent settings are on the AI access
/// pane of the settings window.
enum AgentsScreenState: Equatable {
    /// AI access is off. A log from before stays readable.
    case off
    case serverFailed(AIServerFailure)
    /// AI access is on and no agent has done anything yet.
    case waiting
    case activity
}

@MainActor
struct AgentsScreenModel {
    let environment: AppEnvironment

    var state: AgentsScreenState {
        guard environment.settings.aiEnabled else { return .off }
        let center = environment.aiAccess
        if case .failed(let failure) = center.serverState { return .serverFailed(failure) }
        let quiet = center.approvals.pending.isEmpty && center.sessions.sessions.isEmpty && center.activity.entries.isEmpty
        return quiet ? .waiting : .activity
    }

    func openSettings(openWindow: () -> Void) {
        environment.settingsNavigation.open(.aiAccess, openWindow: openWindow)
    }
}
