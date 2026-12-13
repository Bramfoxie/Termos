import SwiftUI
import TermosDesign
import TermosStore

/// Open terminal sessions. Until the session service lands it lists nothing and says so.
struct SessionsView: View {
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        let sessions = window.environment.sessions.liveSessions
        ServiceScreen(overline: l(.sessionsOverline, sessions.count), title: l(.sidebarSessions), colors: [.green, .teal]) {
            if sessions.isEmpty {
                ServiceEmptyCard(
                    systemImage: "apple.terminal",
                    title: l(.sessionsEmptyTitle),
                    message: l(.sessionsEmptyMessage)
                ) {
                    Button { window.focusQuickConnect() } label: {
                        Label { Text(verbatim: l(.sessionsQuickConnect)) } icon: { Image(systemName: "magnifyingglass") }
                    }
                    .buttonStyle(.prismPrimary)
                    Button { window.selection = .allHosts } label: { Text(verbatim: l(.sessionsBrowseHosts)) }
                        .buttonStyle(.prismSecondary)
                }
            } else {
                GlassList {
                    ForEach(sessions) { session in
                        SummaryRow(session.title, detail: session.startedAt.formatted(.relative(presentation: .named).locale(l.locale)), systemImage: "apple.terminal", color: .green) { EmptyView() }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { window.newHost() } label: {
                    Label { Text(verbatim: l(.toolbarNewHost)) } icon: { Image(systemName: "plus") }
                        .labelStyle(.titleAndIcon)
                }
            }
        }
    }
}

struct TransfersView: View {
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        let transfers = window.environment.transfers.transfers
        ServiceScreen(overline: l(.transfersOverline, transfers.count), title: l(.sidebarTransfers), colors: [.blue, .indigo]) {
            if transfers.isEmpty {
                ServiceEmptyCard(
                    systemImage: "arrow.up.arrow.down",
                    title: l(.transfersEmptyTitle),
                    message: l(.transfersEmptyMessage)
                ) { EmptyView() }
            } else {
                GlassList {
                    ForEach(transfers) { transfer in
                        SummaryRow(transfer.fileName, detail: transfer.progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "", systemImage: transfer.direction == .upload ? "arrow.up" : "arrow.down", color: .blue) { EmptyView() }
                    }
                }
            }
        }
    }
}

struct AIAccessView: View {
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let environment = window.environment
        let visible = environment.library.hosts.filter(\.aiVisible)
        let agents = environment.aiAccess.agents
        ServiceScreen(
            overline: environment.settings.aiEnabled ? l(.aiOverlineOn) : l(.aiOverlineOff),
            title: l(.sidebarAIAccess),
            colors: [.pink, .violet]
        ) {
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    GroupLabel(l(.aiConnectedAgents))
                    GlassCard(padding: 14) {
                        if agents.isEmpty {
                            PanelEmptyState(
                                systemImage: "sparkles",
                                title: environment.settings.aiEnabled ? l(.aiNoAgentsTitle) : l(.aiDisabledTitle),
                                message: environment.settings.aiEnabled ? l(.aiNoAgentsMessage) : l(.aiDisabledMessage)
                            )
                        } else {
                            PanelRows {
                                ForEach(agents) { agent in
                                    SummaryRow(agent.name, detail: "", systemImage: "sparkles", color: .pink) { EmptyView() }
                                }
                            }
                        }
                    }
                    Button { openSettings() } label: {
                        Label { Text(verbatim: l(.aiOpenSettings)) } icon: { Image(systemName: "gearshape") }
                    }
                    .buttonStyle(.prismSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 12) {
                    GroupLabel(l(.aiVisibleHosts))
                    GlassCard(padding: 14) {
                        if visible.isEmpty {
                            PanelEmptyState(systemImage: "eye.slash", title: l(.aiNoVisibleTitle), message: l(.aiNoVisibleMessage))
                        } else {
                            PanelRows {
                                ForEach(visible) { host in
                                    let summary = Presentation.summary(for: host, library: environment.library, decorations: environment.decorations)
                                    Button { window.editHost(host.id) } label: {
                                        HStack(spacing: 10) {
                                            HostTile(symbol: summary.symbol, color: summary.color, size: 22)
                                            Text(verbatim: host.label)
                                                .font(PrismTextStyle.bodyEmphasis.font)
                                                .foregroundStyle(PrismColorToken.inkPrimary)
                                            Spacer()
                                            Text(verbatim: summary.address)
                                                .font(PrismTextStyle.monoCaption.font)
                                                .foregroundStyle(PrismColorToken.inkTertiary)
                                        }
                                        .frame(height: 36)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct ServiceScreen<Content: View>: View {
    var overline: String
    var title: String
    var colors: [HostColor]
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                StorageWarningBanner().padding(.bottom, 16)
                ScreenHeader(overline: overline, title: title).padding(.bottom, 20)
                content
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(WindowBackdrop(colors: colors, intensity: 0.8))
    }
}

private struct ServiceEmptyCard<Actions: View>: View {
    var systemImage: String
    var title: String
    var message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        GlassCard(padding: 32) {
            VStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .prismText(.sectionHead)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Text(verbatim: message)
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                HStack(spacing: 10) { actions }
            }
            .frame(maxWidth: .infinity)
        }
    }
}
