import SwiftUI
import TermosDesign
import TermosStore

struct AIAccessSettingsPane: View {
    let environment: AppEnvironment
    @State private var model: AIAccessSettingsModel
    @State private var portText = ""
    @State private var confirmRegenerate = false
    @State private var copiedConfig = false
    @Environment(\.localizer) private var l

    init(environment: AppEnvironment) {
        self.environment = environment
        _model = State(initialValue: AIAccessSettingsModel(environment: environment))
    }

    var body: some View {
        @Bindable var settings = environment.settings
        let visible = environment.library.hosts.filter(\.aiVisible)
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: l(.settingsAIAccess)) {
                HStack(spacing: 10) {
                    Text(verbatim: l(.aiAllowAgents))
                        .font(PrismTextStyle.body.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                    Toggle(isOn: $settings.aiEnabled) { EmptyView() }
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
                    l(.aiAgentsFigure, environment.aiAccess.agents.count),
                    l(.aiVisibleFigure, visible.count),
                ]
            )
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSection(title: l(.aiServer), note: serverNote) {
                        SettingsRow(title: l(.aiPort), systemImage: "network") {
                            PrismTextField(nil, text: $portText, prompt: String(AppSettings.defaultAIPort), monospaced: true, labelWidth: nil)
                                .frame(width: 90)
                                .accessibilityLabel(Text(verbatim: l(.aiPort)))
                                .onSubmit(commitPort)
                        }
                        tokenRow
                        SettingsRow(title: l(.aiClientConfig), systemImage: "curlybraces") {
                            Button {
                                if let config = model.clientConfiguration {
                                    environment.clipboard.copy(config)
                                    copiedConfig = true
                                }
                            } label: {
                                Label { Text(verbatim: copiedConfig ? l(.aiCopied) : l(.aiCopyConfig)) } icon: { Image(systemName: "doc.on.doc") }
                            }
                            .buttonStyle(.prism(.secondary, size: .small))
                            .fixedSize()
                            .disabled(model.clientConfiguration == nil)
                        }
                    }
                    SettingsSection(title: l(.aiDefaults)) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: l(.aiConfirmationDefault))
                                .font(PrismTextStyle.body.font)
                                .foregroundStyle(PrismColorToken.inkPrimary)
                            PrismSegmentedControl(selection: $settings.aiConfirmation, segments: [
                                PrismSegment(AICommandConfirmation.confirmEach, title: l(.aiPolicyConfirm)),
                                PrismSegment(AICommandConfirmation.autoRun, title: l(.aiPolicyAutoRun)),
                            ], fillsWidth: true)
                        }
                        .padding(12)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: l(.aiCloseBehavior))
                                .font(PrismTextStyle.body.font)
                                .foregroundStyle(PrismColorToken.inkPrimary)
                            PrismSegmentedControl(selection: $settings.aiCloseBehavior, segments: [
                                PrismSegment(AICloseBehavior.ask, title: l(.aiCloseAsk)),
                                PrismSegment(AICloseBehavior.keepAlive, title: l(.aiCloseKeep)),
                                PrismSegment(AICloseBehavior.disconnect, title: l(.aiCloseDisconnect)),
                            ], fillsWidth: true)
                        }
                        .padding(12)
                    }
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSection(title: l(.aiConnectedAgents)) {
                        PanelEmptyState(systemImage: "sparkles", title: l(.aiNoAgentsTitle), message: l(.aiNoAgentsMessage))
                            .padding(12)
                    }
                    SettingsSection(title: l(.aiVisibleHosts), note: l(.aiVisibleHostsNote)) {
                        if visible.isEmpty {
                            PanelEmptyState(systemImage: "eye.slash", title: l(.aiNoVisibleTitle), message: l(.aiNoVisibleMessage))
                                .padding(12)
                        }
                        ForEach(visible) { host in
                            let summary = Presentation.summary(for: host, library: environment.library, decorations: environment.decorations)
                            HStack(spacing: 10) {
                                HostTile(symbol: summary.symbol, color: summary.color, size: 22)
                                Text(verbatim: host.label)
                                    .font(PrismTextStyle.bodyEmphasis.font)
                                    .foregroundStyle(PrismColorToken.inkPrimary)
                                Spacer()
                                Text(verbatim: policyName(environment.decorations.aiPolicy(forHost: host.id)))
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
        .onAppear {
            portText = String(settings.aiPort)
            model.loadToken()
        }
        .onDisappear(perform: commitPort)
        .onChange(of: settings.aiEnabled) { _, _ in Task { await model.applyConfiguration() } }
        .alert(Text(verbatim: l(.aiRegenerateTitle)), isPresented: $confirmRegenerate) {
            Button(role: .destructive) { Task { await model.regenerateToken() } } label: { Text(verbatim: l(.aiRegenerate)) }
            Button(role: .cancel) {} label: { Text(verbatim: l(.commonCancel)) }
        } message: {
            Text(verbatim: l(.aiRegenerateMessage))
        }
    }

    private var serverNote: String {
        switch model.serverState {
        case .stopped: environment.settings.aiEnabled ? l(.aiServerPending, environment.settings.aiPort) : l(.aiServerOff)
        case .running(let port): l(.aiServerRunning, port)
        case .failed(let message): message
        }
    }

    private var tokenRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch model.token {
            case .loaded(let token):
                SecretField(
                    l(.aiToken),
                    systemImage: "key",
                    value: .constant(token),
                    isRevealed: model.isTokenShown,
                    concealedText: l(.aiTokenConcealed),
                    footnote: environment.clipboard.pendingClear ? l(.secretCopiedNote) : nil,
                    labels: SecretField.Labels(reveal: l(.secretReveal), hide: l(.secretHide), copy: l(.secretCopy)),
                    onToggleReveal: { model.isTokenShown.toggle() },
                    onCopy: { model.copyToken() }
                )
                HStack {
                    Spacer()
                    Button { confirmRegenerate = true } label: {
                        Label { Text(verbatim: l(.aiRegenerate)) } icon: { Image(systemName: "arrow.triangle.2.circlepath") }
                    }
                    .buttonStyle(.prismLink)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            case .unknown:
                SettingsRow(title: l(.aiToken), systemImage: "key") { ProgressView().controlSize(.small) }
            case .unavailable:
                SettingsRow(title: l(.aiToken), subtitle: l(.aiTokenUnavailable), systemImage: "key") { EmptyView() }
            }
        }
    }

    private func commitPort() {
        let settings = environment.settings
        if let value = Int(portText.filter(\.isNumber)), value != settings.aiPort {
            settings.aiPort = value
            Task { await model.applyConfiguration() }
        }
        portText = String(settings.aiPort)
    }

    private func policyName(_ policy: HostAIPolicy) -> String {
        switch policy {
        case .followDefault: l(.aiPolicyDefault)
        case .confirmEach: l(.aiPolicyConfirm)
        case .autoRun: l(.aiPolicyAutoRun)
        }
    }
}
