import SwiftUI
import TermosAI
import TermosDesign
import TermosStore

/// The AI access screen of the main window: the server, the token, client setup, the agent
/// sessions, approvals, per-host permissions and the activity log.
struct AIAccessScreen: View {
    @Bindable var window: WindowModel
    @State private var model: AIAccessModel
    @Environment(\.localizer) private var l

    init(window: WindowModel) {
        self.window = window
        _model = State(initialValue: AIAccessModel(environment: window.environment))
    }

    private var environment: AppEnvironment { window.environment }

    var body: some View {
        let center = environment.aiAccess
        let settings = environment.settings
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                StorageWarningBanner().padding(.bottom, 16)
                SettingsTitle(title: l(.sidebarAIAccess)) {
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
                    colors: [.pink, .violet],
                    title: l(.aiHeroTitle),
                    message: l(.aiHeroMessage),
                    figures: [
                        l(.agentSessionsFigure, center.sessions.sessions.count),
                        l(.aiVisibleFigure, environment.library.hosts.filter(\.aiVisible).count),
                    ]
                )
                if !center.approvals.pending.isEmpty {
                    GroupLabel(l(.agentPendingTitle, center.approvals.pending.count)).padding(.bottom, 8)
                    VStack(spacing: 12) {
                        ForEach(center.approvals.pending) { card in
                            AIApprovalCardView(card: card, center: center.approvals, compact: true)
                        }
                    }
                    .padding(.bottom, 24)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 20) {
                        leftColumn.frame(minWidth: 420, maxWidth: .infinity)
                        rightColumn.frame(minWidth: 420, maxWidth: .infinity)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        leftColumn
                        rightColumn
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .frame(maxWidth: 1200, alignment: .leading)
        }
        .background(WindowBackdrop(colors: [.pink, .violet], intensity: 0.8))
        .onDisappear { model.hideToken() }
    }

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            AIServerSection(model: model)
            AIClientSection(model: model)
            AIDefaultsSection(settings: environment.settings)
        }
    }

    private var rightColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            AISessionsSection(window: window)
            AIHostPolicySection(window: window, model: model)
            AIActivitySection(log: environment.aiAccess.activity, library: environment.library)
        }
    }
}

struct AIServerSection: View {
    let model: AIAccessModel
    @State private var portText = ""
    @State private var confirmRotate = false
    @Environment(\.localizer) private var l

    var body: some View {
        let settings = model.settings
        let state = model.serverState
        SettingsSection(title: l(.aiServer), note: l(.agentServerNote)) {
            HStack(spacing: 12) {
                StatusGlyph(status: glyph(state), diameter: 9)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(verbatim: AIPresentation.serverText(state, enabled: settings.aiEnabled, port: settings.aiPort, localizer: l))
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if state == .failed(.tokenAccessDenied) {
                    Button { Task { await model.retryServer() } } label: { Text(verbatim: l(.commonTryAgain)) }
                        .buttonStyle(.prism(.secondary, size: .small))
                        .fixedSize()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 40)
            SettingsRow(title: l(.agentAddress), systemImage: "link") {
                Text(verbatim: model.endpoint)
                    .font(PrismTextStyle.monoCaption.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .textSelection(.enabled)
            }
            SettingsRow(title: l(.aiPort), systemImage: "network") {
                PrismTextField(nil, text: $portText, prompt: String(AppSettings.defaultAIPort), monospaced: true, labelWidth: nil)
                    .frame(width: 90)
                    .accessibilityLabel(Text(verbatim: l(.aiPort)))
                    .onSubmit(commitPort)
            }
            AITokenRow(model: model, onRotate: { confirmRotate = true })
        }
        .onAppear { portText = String(settings.aiPort) }
        .onDisappear(perform: commitPort)
        .alert(Text(verbatim: l(.aiRegenerateTitle)), isPresented: $confirmRotate) {
            Button(role: .destructive) { Task { await model.rotateToken() } } label: { Text(verbatim: l(.aiRegenerate)) }
            Button(role: .cancel) {} label: { Text(verbatim: l(.commonCancel)) }
        } message: {
            Text(verbatim: l(.aiRegenerateMessage))
        }
    }

    private func glyph(_ state: AIServerState) -> ConnectionStatus {
        switch state {
        case .stopped: .idle
        case .starting: .connecting
        case .running: .connected
        case .failed: .failed
        }
    }

    private func commitPort() {
        if let value = Int(portText.filter(\.isNumber)) {
            Task { await model.setPort(value) }
        }
        portText = String(model.settings.aiPort)
    }
}

/// The token, concealed until the owner confirms, with copy and a new token.
struct AITokenRow: View {
    let model: AIAccessModel
    var onRotate: () -> Void
    @Environment(\.localizer) private var l
    @Environment(\.appEnvironment) private var environment

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Image(systemName: "key")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: l(.aiToken))
                        .font(PrismTextStyle.body.font)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    Text(verbatim: model.revealedToken ?? concealedText)
                        .font(model.revealedToken == nil ? PrismTextStyle.caption.font : PrismTextStyle.monoCaption.font)
                        .foregroundStyle(model.revealedToken == nil ? PrismColorToken.inkTertiary : PrismColorToken.inkPrimary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Button { Task { await model.toggleToken(reason: l(.agentTokenRevealReason)) } } label: {
                    Text(verbatim: model.revealedToken == nil ? l(.secretReveal) : l(.secretHide))
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .fixedSize()
                .disabled(model.token == .authenticating)
                Button { Task { await model.copyToken(reason: l(.agentTokenCopyReason)) } } label: {
                    Label { Text(verbatim: l(.secretCopy)) } icon: { Image(systemName: "doc.on.doc") }
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .fixedSize()
                .disabled(model.token == .authenticating)
            }
            HStack {
                if let note {
                    Text(verbatim: note.text)
                        .font(.system(size: 11.5))
                        .foregroundStyle(note.isError ? PrismColorToken.statusBadText : PrismColorToken.inkTertiary)
                }
                if model.token == .failed(.accessDenied) {
                    Button { Task { await model.toggleToken(reason: l(.agentTokenRevealReason)) } } label: { Text(verbatim: l(.commonTryAgain)) }
                        .buttonStyle(.prismLink)
                }
                Spacer()
                Button(action: onRotate) {
                    Label { Text(verbatim: l(.aiRegenerate)) } icon: { Image(systemName: "arrow.triangle.2.circlepath") }
                }
                .buttonStyle(.prismLink)
            }
            .padding(.leading, 28)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }

    private var concealedText: String {
        switch environment?.secretStatus ?? .keychain {
        case .keychain: l(.aiTokenConcealed)
        case .loginKeychain: l(.aiTokenConcealedLogin)
        case .temporary: l(.agentTokenInMemory)
        }
    }

    private var note: (text: String, isError: Bool)? {
        switch model.token {
        case .failed(.authenticationUnavailable): return (l(.secretFailureNoAuth), true)
        case .failed(.authenticationFailed): return (l(.secretFailureAuth), true)
        case .failed(.storeUnavailable): return (l(.aiTokenUnavailable), true)
        case .failed(.accessDenied): return (l(.aiTokenAccessDenied), true)
        case .revealed: return (l(.secretRevealedNote), false)
        case .hidden, .authenticating:
            if model.lastCopied == .token, environment?.clipboard.pendingClear == true { return (l(.secretCopiedNote), false) }
            return nil
        }
    }
}

struct AIClientSection: View {
    @Bindable var model: AIAccessModel
    @Environment(\.localizer) private var l
    @Environment(\.appEnvironment) private var environment

    var body: some View {
        SettingsSection(title: l(.agentClientsTitle), note: l(.agentClientsNote)) {
            VStack(alignment: .leading, spacing: 10) {
                PrismSegmentedControl(
                    selection: $model.client,
                    segments: AIClientKind.allCases.map { PrismSegment($0, title: $0.title) },
                    fillsWidth: true)
                Text(verbatim: model.snippet(for: model.client))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(PrismColorToken.terminalForeground)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background {
                        let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
                        shape.fill(PrismColorToken.terminalBackground).overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
                    }
                    .accessibilityLabel(Text(verbatim: l(.agentSnippetLabel, model.client.title)))
                HStack {
                    Text(verbatim: model.client.location)
                        .font(PrismTextStyle.monoCaption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                    Spacer()
                    if case .snippet(let copied) = model.lastCopied, copied == model.client, environment?.clipboard.pendingClear == true {
                        Text(verbatim: l(.aiCopied))
                            .font(PrismTextStyle.caption.font)
                            .foregroundStyle(PrismColorToken.statusOkText)
                    }
                    Button { Task { await model.copySnippet(model.client, reason: l(.agentTokenCopyReason)) } } label: {
                        Label { Text(verbatim: l(.aiCopyConfig)) } icon: { Image(systemName: "doc.on.doc") }
                    }
                    .buttonStyle(.prism(.secondary, size: .small))
                    .fixedSize()
                    .disabled(model.token == .authenticating)
                }
            }
            .padding(12)
        }
    }
}

struct AIDefaultsSection: View {
    @Bindable var settings: AppSettings
    @Environment(\.localizer) private var l

    var body: some View {
        SettingsSection(title: l(.aiDefaults)) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: l(.aiConfirmationDefault))
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                PrismSegmentedControl(selection: $settings.aiConfirmation, segments: [
                    PrismSegment(AICommandConfirmation.confirmEach, title: l(.aiPolicyConfirm)),
                    PrismSegment(AICommandConfirmation.autoRun, title: l(.aiPolicyAutoRun)),
                ], fillsWidth: true)
                Text(verbatim: AIPresentation.defaultConfirmationNote(localizer: l))
                    .font(PrismTextStyle.caption.font)
                    .lineSpacing(2)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: l(.agentShowTabs))
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                PrismSegmentedControl(selection: $settings.aiShowsTabs, segments: [
                    PrismSegment(true, title: l(.agentTabShow)),
                    PrismSegment(false, title: l(.agentTabHide)),
                ], fillsWidth: true)
                .accessibilityLabel(Text(verbatim: l(.agentShowTabs)))
                Text(verbatim: AIPresentation.defaultTabNote(showsTabs: settings.aiShowsTabs, localizer: l))
                    .font(PrismTextStyle.caption.font)
                    .lineSpacing(2)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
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
}

private struct AISessionsSection: View {
    let window: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        let center = window.environment.aiAccess
        let sessions = center.sessions.sessions
        SettingsSection(title: l(.agentSessionsTitle)) {
            if sessions.isEmpty {
                PanelEmptyState(
                    systemImage: "sparkles",
                    title: window.environment.settings.aiEnabled ? l(.agentNoSessionsTitle) : l(.aiDisabledTitle),
                    message: window.environment.settings.aiEnabled ? l(.agentNoSessionsMessage) : l(.agentDisabledMessage))
                    .padding(12)
            }
            ForEach(sessions) { watch in
                row(watch, center: center)
            }
        }
    }

    private func row(_ watch: AIWatchSession, center: AIAccessCenter) -> some View {
        let summary = AIPresentation.summary(watch, library: window.environment.library)
        let waiting = !center.approvals.cards(forSession: watch.id).isEmpty
        let needsUser: Bool = if case .waitingForUser = watch.state { true } else { false }
        let commands = watch.transcript.filter { $0.kind == .command }.count
        return HStack(spacing: 10) {
            HostTile(symbol: summary.symbol, color: summary.color, size: 28)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 14, height: 14)
                        .background(Circle().fill(PrismGradient.brand))
                        .offset(x: 4, y: 4)
                        .accessibilityHidden(true)
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: summary.name)
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Text(verbatim: l(.agentCommandsCount, commands))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
            }
            Spacer(minLength: 8)
            StatusLabel(
                AIPresentation.stateText(watch, waitingForApproval: waiting, localizer: l),
                status: needsUser || waiting ? .connecting : AIPresentation.status(watch.state), size: .small)
            Button { window.show(watch.id) } label: { Text(verbatim: needsUser ? l(.agentAnswer) : l(.agentShowTab)) }
                .buttonStyle(.prism(needsUser ? .primary : .secondary, size: .small))
                .fixedSize()
            Button { center.sessions.stop(watch.id) } label: { Text(verbatim: l(.agentStopShort)) }
                .buttonStyle(.prism(.destructive, size: .small))
                .fixedSize()
                .accessibilityLabel(Text(verbatim: l(.agentStopHost, summary.name)))
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 52)
        .accessibilityElement(children: .contain)
    }
}

private struct AIHostPolicySection: View {
    let window: WindowModel
    let model: AIAccessModel
    @Environment(\.localizer) private var l

    var body: some View {
        let hosts = window.environment.library.hosts
        SettingsSection(title: l(.agentHostsTitle), note: model.policyError ?? l(.agentHostsNote)) {
            if hosts.isEmpty {
                PanelEmptyState(systemImage: "server.rack", title: l(.aiNoVisibleTitle), message: l(.agentNoHostsMessage))
                    .padding(12)
            }
            ForEach(hosts) { host in
                row(host)
            }
        }
    }

    private func row(_ host: HostSnapshot) -> some View {
        let summary = Presentation.summary(for: host, library: window.environment.library)
        return HStack(spacing: 10) {
            HostTile(symbol: summary.symbol, color: summary.color, size: 22)
            Button { window.editHost(host.id) } label: {
                Text(verbatim: host.label)
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(host.aiVisible ? PrismColorToken.inkPrimary : PrismColorToken.inkTertiary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            Spacer(minLength: 8)
            if host.aiVisible {
                Menu {
                    Picker(selection: Binding(get: { host.aiConfirmation }, set: { value in Task { await model.setConfirmation(value, host: host.id) } })) {
                        ForEach(HostCommandConfirmation.allCases, id: \.self) { value in
                            Text(verbatim: AIPresentation.confirmationName(value, localizer: l)).tag(value)
                        }
                    } label: { EmptyView() }
                    .pickerStyle(.inline)
                } label: {
                    Text(verbatim: AIPresentation.confirmationName(host.aiConfirmation, localizer: l))
                }
                .menuStyle(.button)
                .buttonStyle(.prism(.secondary, size: .small))
                .fixedSize()
                .accessibilityLabel(Text(verbatim: l(.aiConfirmationDefault)))
                Menu {
                    Picker(selection: Binding(get: { host.aiTab }, set: { value in Task { await model.setTab(value, host: host.id) } })) {
                        ForEach(HostAITabVisibility.allCases, id: \.self) { value in
                            Text(verbatim: AIPresentation.tabName(value, localizer: l)).tag(value)
                        }
                    } label: { EmptyView() }
                    .pickerStyle(.inline)
                } label: {
                    Label { Text(verbatim: AIPresentation.tabName(host.aiTab, localizer: l)) } icon: { Image(systemName: "rectangle.stack") }
                }
                .menuStyle(.button)
                .buttonStyle(.prism(.secondary, size: .small))
                .fixedSize()
                .accessibilityLabel(Text(verbatim: l(.agentShowTabs)))
            }
            Toggle(isOn: Binding(get: { host.aiVisible }, set: { value in Task { await model.setVisible(value, host: host.id) } })) {
                EmptyView()
            }
            .toggleStyle(PrismSwitchToggleStyle())
            .fixedSize()
            .accessibilityLabel(Text(verbatim: l(.agentVisibleToggle, host.label)))
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .accessibilityElement(children: .contain)
    }
}

private struct AIActivitySection: View {
    let log: AIActivityLog
    let library: Library
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                GroupLabel(l(.agentActivityTitle))
                Spacer()
                if !log.entries.isEmpty {
                    Button { log.clear() } label: { Text(verbatim: l(.commonClear)) }
                        .buttonStyle(.prismLink)
                }
            }
            .padding(.bottom, 8)
            PrismGroup {
                if log.entries.isEmpty {
                    PanelEmptyState(systemImage: "list.bullet.rectangle", title: l(.agentActivityEmpty), message: l(.agentActivityEmptyMessage))
                        .padding(12)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(log.entries.prefix(200)) { entry in
                            row(entry)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            Text(verbatim: l(.agentActivityNote))
                .font(.system(size: 11.5))
                .foregroundStyle(PrismColorToken.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .padding(.horizontal, 4)
        }
        .padding(.bottom, 22)
    }

    private func row(_ entry: AIActivityEntry) -> some View {
        let result = AIPresentation.result(entry.result, localizer: l)
        let color = entry.hostID.flatMap { library.host($0) }.map { Presentation.summary(for: $0, library: library).color }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: entry.date.formatted(.dateTime.hour().minute().second().locale(l.locale)))
                .foregroundStyle(PrismColorToken.inkTertiary)
            if !entry.hostLabel.isEmpty {
                HStack(spacing: 4) {
                    Circle().fill(color.map { AnyShapeStyle($0.color) } ?? AnyShapeStyle(PrismColorToken.inkTertiary)).frame(width: 6, height: 6)
                    Text(verbatim: entry.hostLabel)
                }
                .foregroundStyle(PrismColorToken.inkSecondary)
            }
            Text(verbatim: AIPresentation.action(entry.action, localizer: l))
                .foregroundStyle(PrismColorToken.accent)
            Text(verbatim: entry.detail)
                .foregroundStyle(PrismColorToken.inkPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            Text(verbatim: result.text)
                .foregroundStyle(result.isFailure ? PrismColorToken.statusBadText : PrismColorToken.statusOkText)
            Text(verbatim: AIPresentation.duration(entry.duration, localizer: l))
                .foregroundStyle(PrismColorToken.inkTertiary)
        }
        .font(PrismTextStyle.monoCaption.font)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .help(Text(verbatim: entry.detail))
        .accessibilityElement(children: .combine)
    }
}
