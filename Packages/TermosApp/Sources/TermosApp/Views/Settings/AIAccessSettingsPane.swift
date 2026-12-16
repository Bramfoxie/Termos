import SwiftUI
import TermosDesign
import TermosStore

struct AIAccessSettingsPane: View {
    let environment: AppEnvironment
    @State private var model: AIAccessModel
    @Environment(\.localizer) private var l

    init(environment: AppEnvironment) {
        self.environment = environment
        _model = State(initialValue: AIAccessModel(environment: environment))
    }

    var body: some View {
        let settings = environment.settings
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: l(.settingsAIAccess))
            SettingsHero(systemImage: "sparkles", colors: [.pink, .coral], title: l(.aiAllowAgents), message: l(.aiHeroMessage)) {
                Toggle(isOn: Binding(get: { settings.aiEnabled }, set: { value in Task { await model.setEnabled(value) } })) {
                    EmptyView()
                }
                .toggleStyle(PrismSwitchToggleStyle())
                .fixedSize()
                .accessibilityLabel(Text(verbatim: l(.aiAllowAgents)))
            }
            // One column: in two, the segmented controls and the client tabs of this
            // narrow pane cut their titles.
            AIDefaultsSection(settings: settings)
            AIServerSection(model: model)
            AIClientSection(model: model)
            AIHostPolicySection(environment: environment, model: model)
        }
        .onDisappear { model.hideToken() }
    }
}
