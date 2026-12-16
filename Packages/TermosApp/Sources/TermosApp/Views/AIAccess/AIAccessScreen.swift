import SwiftUI
import TermosAI
import TermosDesign
import TermosStore

/// The AI access screen of the main window: what waits for the user, the agent sessions and
/// the activity log. The settings are on the AI access pane of the settings window.
struct AIAccessScreen: View {
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l

    private var environment: AppEnvironment { window.environment }

    var body: some View {
        let center = environment.aiAccess
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                StorageWarningBanner().padding(.bottom, 16)
                SettingsTitle(title: l(.sidebarAIAccess))
                if !center.approvals.pending.isEmpty {
                    GroupLabel(l(.agentPendingTitle, center.approvals.pending.count)).padding(.bottom, 8)
                    VStack(spacing: 12) {
                        ForEach(center.approvals.pending) { card in
                            AIApprovalCardView(card: card, center: center.approvals, compact: true)
                        }
                    }
                    .padding(.bottom, 24)
                }
                AISessionsSection(window: window)
                AIActivitySection(log: environment.aiAccess.activity, library: environment.library)
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .frame(maxWidth: 1200, alignment: .leading)
        }
        .background(WindowBackdrop(colors: [.pink, .violet], intensity: 0.8))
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
