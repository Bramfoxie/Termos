import Foundation
import SwiftUI
import TermosAI
import TermosDesign
import TermosStore

/// The agents screen of the main window: what waits for the user, the agent sessions and
/// the activity log. The settings are on the AI access pane of the settings window.
struct AgentsScreen: View {
    @Bindable var window: WindowModel
    @State private var viewportHeight: CGFloat = 0
    @State private var topHeight: CGFloat = 0
    @State private var stopping: (id: UUID, host: String)?
    @Environment(\.localizer) private var l
    @Environment(\.openSettings) private var openSettings

    private static let bottomPadding: CGFloat = 24

    private var environment: AppEnvironment { window.environment }
    private var model: AgentsScreenModel { AgentsScreenModel(environment: environment) }

    var body: some View {
        let state = model.state
        let log = environment.aiAccess.activity
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                top(state)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topHeight = $0 }
                if state == .activity || !log.entries.isEmpty {
                    // The log reaches the bottom of the window while it is short.
                    AIActivitySection(
                        log: log, library: environment.library,
                        minHeight: max(220, viewportHeight - topHeight - Self.bottomPadding))
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, Self.bottomPadding)
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { _, height in
            viewportHeight = height
        }
        .fadingUnderToolbar()
        .background(WindowBackdrop(colors: [.pink, .violet], intensity: 0.8))
        .agentStopConfirmation(
            isPresented: Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } }),
            host: stopping?.host ?? "", localizer: l
        ) {
            if let stopping { window.closeWatch(stopping.id, endingSession: true) }
        }
    }

    private func top(_ state: AgentsScreenState) -> some View {
        let center = environment.aiAccess
        return VStack(alignment: .leading, spacing: 0) {
            StorageWarningBanner().padding(.bottom, 16)
            ScreenHeader(
                overline: l(.agentSessionsCount, center.sessions.sessions.count),
                title: l(.sidebarAgents)
            ) {
                // The cards of the other states have their own button to the settings.
                if state == .activity || state == .waiting {
                    Button(action: showSettings) {
                        Label { Text(verbatim: l(.agentScreenSettings)) } icon: { Image(systemName: "gearshape") }
                    }
                    .buttonStyle(.prism(.secondary, size: .small))
                    .fixedSize()
                    // Centres the button on the title line.
                    .padding(.bottom, 6)
                }
            }
            .padding(.bottom, 20)
            if !center.approvals.pending.isEmpty {
                GroupLabel(l(.agentPendingTitle, center.approvals.pending.count)).padding(.bottom, 8)
                VStack(spacing: 12) {
                    ForEach(center.approvals.pending) { card in
                        AIApprovalCardView(card: card, center: center.approvals, compact: true)
                    }
                }
                .padding(.bottom, 24)
            }
            stateCard(state)
            if !center.sessions.sessions.isEmpty {
                AISessionsSection(window: window, stopping: $stopping)
            }
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private func stateCard(_ state: AgentsScreenState) -> some View {
        switch state {
        case .off:
            ServiceEmptyCard(systemImage: "sparkles", title: l(.aiDisabledTitle), message: l(.agentOffMessage)) {
                openSettingsButton
            }
            .padding(.bottom, 24)
        case .serverFailed(let failure):
            ServiceEmptyCard(
                systemImage: "exclamationmark.triangle", title: l(.agentServerFailedTitle),
                message: AIPresentation.serverText(
                    .failed(failure), enabled: true, port: environment.settings.aiPort, localizer: l)
            ) {
                openSettingsButton
            }
            .padding(.bottom, 24)
        case .waiting:
            ServiceEmptyCard(systemImage: "sparkles", title: l(.agentWaitingTitle), message: l(.agentWaitingMessage)) {
                EmptyView()
            }
        case .activity:
            EmptyView()
        }
    }

    private var openSettingsButton: some View {
        Button(action: showSettings) { Text(verbatim: l(.agentOpenSettings)) }
            .buttonStyle(.prismPrimary)
    }

    private func showSettings() {
        model.openSettings { openSettings() }
    }
}

private struct AISessionsSection: View {
    let window: WindowModel
    @Binding var stopping: (id: UUID, host: String)?
    @Environment(\.localizer) private var l

    var body: some View {
        let center = window.environment.aiAccess
        let sessions = center.sessions.sessions
        VStack(alignment: .leading, spacing: 0) {
            GroupLabel(l(.agentSessionsTitle)).padding(.bottom, 8)
            GlassList {
                ForEach(sessions) { watch in
                    row(watch, center: center)
                }
            }
        }
        .padding(.bottom, 24)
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
            Button { stopping = (watch.id, summary.name) } label: { Text(verbatim: l(.agentStopShort)) }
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
    let minHeight: CGFloat
    @State private var width: CGFloat = 0
    @Environment(\.localizer) private var l

    /// Below this width a row takes two lines, so the command keeps a readable part.
    private static let columnsWidth: CGFloat = 760
    private static let headerHeight: CGFloat = PrismControlSize.regular.height + 8
    private static let noteHeight: CGFloat = 26

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                GroupLabel(l(.agentActivityTitle))
                Spacer()
                if !log.entries.isEmpty {
                    Button { log.clear() } label: { Text(verbatim: l(.commonClear)) }
                        .buttonStyle(.prismLink)
                        .fixedSize()
                }
            }
            .frame(height: PrismControlSize.regular.height)
            .frame(height: Self.headerHeight, alignment: .top)
            VStack(spacing: 0) {
                if log.entries.isEmpty {
                    PanelEmptyState(systemImage: "list.bullet.rectangle", title: l(.agentActivityEmpty), message: l(.agentActivityEmptyMessage))
                        .padding(16)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(log.entries) { entry in
                            row(entry, isFirst: entry.id == log.entries.first?.id)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: max(0, minHeight - Self.headerHeight - Self.noteHeight), alignment: .top)
            .prismGlass(in: shape)
            .clipShape(shape)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            Text(verbatim: l(.agentActivityNote))
                .font(.system(size: 11.5))
                .foregroundStyle(PrismColorToken.inkTertiary)
                .lineLimit(1)
                .frame(height: Self.noteHeight, alignment: .bottom)
                .padding(.horizontal, 4)
                .help(Text(verbatim: l(.agentActivityNote)))
        }
    }

    private func row(_ entry: AIActivityEntry, isFirst: Bool) -> some View {
        VStack(spacing: 0) {
            if !isFirst {
                PrismHairline()
            }
            Group {
                if width >= Self.columnsWidth {
                    columns(entry)
                } else {
                    lines(entry)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
        }
        .help(Text(verbatim: entry.detail))
        .accessibilityElement(children: .combine)
    }

    private func columns(_ entry: AIActivityEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            time(entry).frame(width: 64, alignment: .leading)
            host(entry).frame(width: 130, alignment: .leading)
            action(entry).frame(width: 158, alignment: .leading)
            detail(entry).frame(maxWidth: .infinity, alignment: .leading)
            result(entry)
                .multilineTextAlignment(.trailing)
                .frame(width: 130, alignment: .trailing)
            duration(entry).frame(width: 64, alignment: .trailing)
        }
    }

    private func lines(_ entry: AIActivityEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                time(entry)
                host(entry)
                action(entry)
                Spacer(minLength: 8)
                result(entry).multilineTextAlignment(.trailing)
                duration(entry)
            }
            if !entry.detail.isEmpty {
                detail(entry)
            }
        }
    }

    private func time(_ entry: AIActivityEntry) -> some View {
        Text(verbatim: entry.date.formatted(.dateTime.hour().minute().second().locale(l.locale)))
            .font(PrismTextStyle.monoCaption.font)
            .foregroundStyle(PrismColorToken.inkTertiary)
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder
    private func host(_ entry: AIActivityEntry) -> some View {
        let color = entry.hostID.flatMap { library.host($0) }.map { Presentation.summary(for: $0, library: library).color }
        HStack(spacing: 6) {
            if !entry.hostLabel.isEmpty {
                Circle()
                    .fill(color.map { AnyShapeStyle($0.color) } ?? AnyShapeStyle(PrismColorToken.inkTertiary))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(verbatim: entry.hostLabel)
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func action(_ entry: AIActivityEntry) -> some View {
        Text(verbatim: AIPresentation.action(entry.action, localizer: l))
            .font(PrismTextStyle.caption.font)
            .foregroundStyle(PrismColorToken.accent)
            .lineLimit(1)
    }

    private func detail(_ entry: AIActivityEntry) -> some View {
        Text(verbatim: entry.detail)
            .font(PrismTextStyle.monoCaption.font)
            .foregroundStyle(PrismColorToken.inkPrimary)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private func result(_ entry: AIActivityEntry) -> some View {
        let result = AIPresentation.result(entry.result, localizer: l)
        return Text(verbatim: result.text)
            .font(PrismTextStyle.caption.font)
            .foregroundStyle(result.isFailure ? PrismColorToken.statusBadText : PrismColorToken.statusOkText)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func duration(_ entry: AIActivityEntry) -> some View {
        Text(verbatim: AIPresentation.duration(entry.duration, localizer: l))
            .font(PrismTextStyle.caption.font.monospacedDigit())
            .foregroundStyle(PrismColorToken.inkTertiary)
            .lineLimit(1)
    }
}
