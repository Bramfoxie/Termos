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
        let visible = environment.library.hosts.filter(\.aiVisible)
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: l(.settingsAIAccess)) {
                HStack(spacing: 10) {
                    Text(verbatim: l(.aiAllowAgents))
                        .font(PrismTextStyle.body.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                    Toggle(isOn: Binding(get: { settings.aiEnabled }, set: { value in Task { await model.setEnabled(value) } })) {
                        EmptyView()
                    }
                    .toggleStyle(PrismSwitchToggleStyle())
                    .fixedSize()
                    .accessibilityLabel(Text(verbatim: l(.aiAllowAgents)))
                }
            }
            SettingsHero(
                systemImage: "sparkles",
                colors: [.pink, .coral],
                title: l(.aiHeroTitle),
                message: l(.aiHeroMessage),
                figures: [
                    l(.agentSessionsFigure, environment.aiAccess.sessions.sessions.count),
                    l(.aiVisibleFigure, visible.count),
                ]
            )
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 0) {
                    AIServerSection(model: model)
                    AIClientSection(model: model)
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 0) {
                    AIDefaultsSection(settings: settings)
                    SettingsSection(title: l(.aiVisibleHosts), note: l(.aiVisibleHostsNote)) {
                        if visible.isEmpty {
                            PanelEmptyState(systemImage: "eye.slash", title: l(.aiNoVisibleTitle), message: l(.aiNoVisibleMessage))
                                .padding(12)
                        }
                        ForEach(visible) { host in
                            let summary = Presentation.summary(for: host, library: environment.library)
                            HStack(spacing: 10) {
                                HostTile(symbol: summary.symbol, color: summary.color, size: 22)
                                Text(verbatim: host.label)
                                    .font(PrismTextStyle.bodyEmphasis.font)
                                    .foregroundStyle(PrismColorToken.inkPrimary)
                                Spacer()
                                Text(verbatim: AIPresentation.confirmationName(host.aiConfirmation, localizer: l))
                                    .font(PrismTextStyle.caption.font)
                                    .foregroundStyle(PrismColorToken.inkSecondary)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 40)
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .onDisappear { model.hideToken() }
    }
}
