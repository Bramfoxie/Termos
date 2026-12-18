import SwiftUI
import TermosAI
import TermosDesign
import TermosSession
import TermosTerminal

/// An agent session in a tab: its output live and read-only, its pending approvals, and a
/// panel with the host's permissions and the session's history.
struct AIWatchTabContent: View {
    let window: WindowModel
    let watch: AIWatchSession
    let summary: HostSummary
    @Environment(\.localizer) private var l

    private var approvals: AIApprovalCenter { window.environment.aiAccess.approvals }

    var body: some View {
        let cards = approvals.cards(forSession: watch.id)
        HStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                TerminalView(session: watch.terminal, wantsFocus: false)
                    .padding(.horizontal, 28)
                    .padding(.top, 20)
                    .padding(.bottom, 20)
                    .accessibilityLabel(Text(verbatim: l(.agentTerminalLabel, summary.name)))
                overlay
                if !cards.isEmpty {
                    // Cards that do not fit scroll inside the tab; the oldest, which expires
                    // first, stays at the top.
                    ViewThatFits(in: .vertical) {
                        cardStack(cards)
                        ScrollView { cardStack(cards) }
                            .clipped()
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.smooth(duration: 0.2), value: cards.map(\.id))
            .agentEdge(watch.isRunning || !cards.isEmpty, cornerRadius: 0)
            AIWatchPanel(window: window, watch: watch, summary: summary)
                .frame(width: 300)
                .padding(.top, 8)
                .padding(.trailing, 12)
                .padding(.bottom, 12)
        }
    }

    private func cardStack(_ cards: [AIPendingApproval]) -> some View {
        VStack(spacing: 10) {
            ForEach(cards) { card in
                AIApprovalCardView(card: card, center: approvals)
            }
        }
        .frame(maxWidth: 760)
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
    }

    @ViewBuilder private var overlay: some View {
        switch watch.state {
        case .idle, .connected, .closed:
            EmptyView()
        case .connecting(let progress):
            Scrim()
            ConnectingCard(summary: summary, progress: progress, title: l(.agentConnectingTitle, summary.name)) {
                window.environment.aiAccess.sessions.stop(watch.id)
            }
            .frame(maxHeight: .infinity)
        case .waitingForUser(let prompt):
            Scrim()
            VStack(spacing: 12) {
                Text(verbatim: l(.agentPromptNote))
                    .font(PrismTextStyle.callout.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                SessionPromptCard(prompt: prompt, host: summary, secretRejected: false) { watch.command.answer($0, to: prompt) }
            }
            .frame(maxHeight: .infinity)
        case .failed(let failure):
            Scrim(strength: .soft)
            VStack(spacing: 8) {
                Text(verbatim: l(.agentFailedTitle, summary.name))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Text(verbatim: l.message(for: failure))
                    .font(PrismTextStyle.callout.font)
                    .foregroundStyle(PrismColorToken.statusBadText)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(width: 400)
            .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
            .frame(maxHeight: .infinity)
        }
    }
}

/// Who drives the tab, and the button that changes it, for the title bar.
struct AIDrivingCapsule: View {
    let window: WindowModel
    let watch: AIWatchSession
    @Environment(\.localizer) private var l

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PrismGradient.brand)
                .accessibilityHidden(true)
            if watch.isTakenOver {
                Text(verbatim: l(.agentYouDrive))
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Button { window.handBack(watch.id) } label: {
                    Label { Text(verbatim: l(.agentHandBack)) } icon: { Image(systemName: "arrow.uturn.backward") }
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .fixedSize()
            } else {
                Text(verbatim: l(.agentDriving))
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Text(verbatim: l(.agentYouWatch))
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                Button { window.takeOver(watch.id) } label: {
                    Label { Text(verbatim: l(.agentTakeOver)) } icon: { Image(systemName: "hand.raised") }
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .fixedSize()
                .help(Text(verbatim: l(.agentTakeOverHelp)))
            }
        }
        .lineLimit(1)
        .padding(.leading, 14)
        .padding(.trailing, 5)
        .frame(height: 34)
        .prismGlass(in: Capsule(), level: .strong)
        .accessibilityElement(children: .contain)
    }
}

extension View {
    /// Asks before an agent session is stopped, which ends the command it runs.
    func agentStopConfirmation(isPresented: Binding<Bool>, host: String, localizer l: Localizer, stop: @escaping () -> Void) -> some View {
        alert(Text(verbatim: l(.agentStopTitle, host)), isPresented: isPresented) {
            Button(role: .destructive, action: stop) { Text(verbatim: l(.agentStop)) }
            Button(role: .cancel) {} label: { Text(verbatim: l(.commonCancel)) }
        } message: {
            Text(verbatim: l(.agentStopMessage))
        }
    }
}

/// The side panel of an agent tab.
private struct AIWatchPanel: View {
    let window: WindowModel
    let watch: AIWatchSession
    let summary: HostSummary
    @State private var confirmStop = false
    @Environment(\.localizer) private var l

    var body: some View {
        let environment = window.environment
        let host = environment.library.host(watch.hostID)
        let policy = host.map { AIPolicy.commandPolicy($0, defaults: environment.aiAccess.defaults) } ?? .confirmEach
        VStack(alignment: .leading, spacing: 0) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                let waiting = !environment.aiAccess.approvals.cards(forSession: watch.id).isEmpty
                HStack(alignment: .top, spacing: 12) {
                    BrandMark(size: 36, glyph: .system("sparkles"))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: l(.agentSessionTitle))
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(PrismColorToken.inkPrimary)
                        Text(verbatim: l(.agentSessionStarted, l.elapsed(since: watch.startedAt, now: context.date)))
                            .font(PrismTextStyle.caption.font)
                            .foregroundStyle(PrismColorToken.inkTertiary)
                        StatusLabel(
                            AIPresentation.stateText(watch, waitingForApproval: waiting, localizer: l),
                            status: waiting ? .connecting : AIPresentation.status(watch.state), size: .small)
                            .padding(.top, 2)
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.bottom, 16)
            GroupLabel(l(.agentPermissions))
            PanelRows {
                permission("eye", l(.agentPermissionOutput), value: l(.agentPermissionAllowed), positive: true)
                permission("apple.terminal", l(.agentPermissionCommands),
                           value: policy == .confirmEach ? l(.aiPolicyConfirm) : l(.aiPolicyAutoRun), positive: nil)
                permission("key", l(.agentPermissionSecrets), value: l(.agentPermissionNever), positive: false)
            }
            .padding(.horizontal, 12)
            .background(panelBackground)
            .padding(.top, 8)
            GroupLabel(l(.agentHistory))
                .padding(.top, 18)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if watch.transcript.isEmpty {
                            Text(verbatim: l(.agentHistoryEmpty))
                                .font(PrismTextStyle.caption.font)
                                .foregroundStyle(PrismColorToken.inkTertiary)
                                .padding(12)
                        }
                        ForEach(watch.transcript) { entry in
                            historyRow(entry).id(entry.id)
                        }
                    }
                }
                .onChange(of: watch.transcript.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
            .frame(maxHeight: .infinity)
            .background(panelBackground)
            .padding(.top, 8)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { panelButtons }
                VStack(spacing: 8) { panelButtons }
            }
            .padding(.top, 14)
        }
        .padding(16)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous), level: .bright)
        .agentStopConfirmation(isPresented: $confirmStop, host: summary.name, localizer: l) {
            window.closeWatch(watch.id, endingSession: true)
        }
    }

    @ViewBuilder private var panelButtons: some View {
        if watch.isTakenOver {
            Button { window.handBack(watch.id) } label: { Text(verbatim: l(.agentHandBack)).fixedSize() }
                .buttonStyle(.prism(.secondary, fullWidth: true))
        } else {
            Button { window.takeOver(watch.id) } label: { Text(verbatim: l(.agentTakeOver)).fixedSize() }
                .buttonStyle(.prism(.secondary, fullWidth: true))
        }
        Button { confirmStop = true } label: { Text(verbatim: l(.agentStop)).fixedSize() }
            .buttonStyle(.prism(.destructive, fullWidth: true))
    }

    private var panelBackground: some View {
        RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
            .fill(PrismColorToken.field)
            .overlay(RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous).strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
    }

    private func permission(_ icon: String, _ title: String, value: String, positive: Bool?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(PrismColorToken.inkSecondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(PrismTextStyle.body.font)
                .foregroundStyle(PrismColorToken.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Text(verbatim: value)
                .font(PrismTextStyle.caption.font.weight(.semibold))
                .foregroundStyle(positive == true ? PrismColorToken.statusOkText : positive == false ? PrismColorToken.statusBadText : PrismColorToken.inkSecondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)
        .frame(minHeight: 36)
        .accessibilityElement(children: .combine)
    }

    private func historyRow(_ entry: AITranscriptEntry) -> some View {
        let (outcome, color) = outcomeText(entry.outcome)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: entry.kind == .command ? "$" : entry.kind == .upload ? "\u{2191}" : "\u{2193}")
                .foregroundStyle(PrismColorToken.inkTertiary)
            Text(verbatim: entry.text)
                .foregroundStyle(PrismColorToken.inkPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            Text(verbatim: outcome)
                .foregroundStyle(color)
        }
        .font(PrismTextStyle.monoCaption.font)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .help(Text(verbatim: entry.text))
        .accessibilityElement(children: .combine)
    }

    private func outcomeText(_ outcome: AITranscriptEntry.Outcome) -> (String, PrismColorToken) {
        switch outcome {
        case .running: (l(.agentStateRunning), PrismColorToken.statusWarnText)
        case .exited(0): ("0", PrismColorToken.statusOkText)
        case .exited(let code): (String(code), PrismColorToken.statusBadText)
        case .completed(let bytes): (AIPresentation.bytes(bytes, l), PrismColorToken.statusOkText)
        case .stopUnconfirmed: (l(.agentResultStopUnconfirmed), PrismColorToken.statusBadText)
        case .failed(let failure): (AIPresentation.failure(failure, localizer: l), PrismColorToken.statusBadText)
        }
    }
}
