import SwiftUI
import TermosDesign
import TermosSession
import TermosStore

struct HomeView: View {
    @Bindable var window: WindowModel
    @State private var model: HomeViewModel
    @State private var isEditingPinned = false
    @State private var width: CGFloat = 1200
    @Environment(\.localizer) private var l
    @Environment(\.openSettings) private var openSettings

    init(window: WindowModel) {
        self.window = window
        _model = State(initialValue: HomeViewModel(environment: window.environment))
    }

    private var environment: AppEnvironment { window.environment }

    var body: some View {
        Group {
            if model.isFirstLaunch {
                WelcomeView(window: window)
            } else {
                content
            }
        }
        .background(WindowBackdrop(colors: model.isFirstLaunch ? [.coral, .pink, .violet] : model.ambientColors, intensity: model.isFirstLaunch ? 0.7 : 1))
        .toolbar { toolbar }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarSpacer(.flexible)
        ToolbarItem(placement: .automatic) {
            if !model.isFirstLaunch {
                LayoutPicker(layout: Bindable(environment.settings).homeLayout)
            }
        }
        ToolbarItem(placement: .automatic) {
            Button { window.newHost() } label: {
                Label { Text(verbatim: l(.toolbarNewHost)) } icon: { Image(systemName: "plus") }
                    .labelStyle(.titleAndIcon)
            }
            .help(Text(verbatim: l(.toolbarNewHostHelp)))
        }
    }

    private var content: some View {
        ScrollView {
            let wide = width >= 1060
            VStack(alignment: .leading, spacing: 0) {
                StorageWarningBanner().padding(.bottom, 16)
                if wide {
                    HStack(alignment: .top, spacing: 24) {
                        mainColumn
                        sideColumn.frame(width: 316).padding(.top, 70)
                    }
                } else {
                    mainColumn
                    sideColumn.padding(.top, 28)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private var mainColumn: some View {
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: 0) {
                ScreenHeader(overline: Presentation.homeDate(context.date, localizer: l), title: l(.homeTitle))
                QuickConnectView(window: window)
                    .padding(.top, 18)
                liveSessions
                pinned(now: context.date)
                recent(now: context.date)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var liveSessions: some View {
        let sessions = model.sessions
        SectionHeader(
            l(.homeLiveSessions),
            actionTitle: sessions.count > 3 ? l(.homeShowAllSessions) : nil,
            action: sessions.count > 3 ? { window.selection = .sessions } : nil
        )
        .padding(.top, 28)
        .padding(.bottom, 12)
        if sessions.isEmpty {
            GlassCard(padding: 14) {
                PanelEmptyState(systemImage: "apple.terminal", title: l(.homeLiveSessionsEmptyTitle), message: l(.homeLiveSessionsEmptyMessage))
            }
        } else {
            LiveSessionGrid(window: window, handles: Array(sessions.prefix(3)))
        }
    }

    @ViewBuilder private func pinned(now: Date) -> some View {
        let pinned = model.pinnedHosts
        SectionHeader(
            l(.homePinned),
            actionTitle: pinned.isEmpty ? nil : (isEditingPinned ? l(.commonDone) : l(.commonEdit)),
            action: pinned.isEmpty ? nil : { isEditingPinned.toggle() }
        )
        .padding(.top, 28)
        .padding(.bottom, 12)
        if pinned.isEmpty {
            GlassCard(padding: 14) {
                PanelEmptyState(systemImage: "pin", title: l(.homePinnedEmptyTitle), message: l(.homePinnedEmptyMessage))
            }
        } else if environment.settings.homeLayout == .grid {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 16)], spacing: 16) {
                ForEach(pinned) { host in
                    HostCard(host: host, window: window, now: now)
                        .overlay(alignment: .topTrailing) { unpinBadge(host) }
                        .pinnedDrop(host: host, actions: window.actions)
                }
            }
        } else {
            GlassList {
                ForEach(pinned) { host in
                    HostRow(host: host, window: window, now: now)
                        .overlay(alignment: .trailing) { unpinBadge(host).padding(.trailing, 4) }
                        .pinnedDrop(host: host, actions: window.actions)
                }
            }
        }
    }

    @ViewBuilder private func unpinBadge(_ host: HostSnapshot) -> some View {
        if isEditingPinned {
            PrismIconButton(systemImage: "pin.slash", accessibilityLabel: l(.hostUnpinNamed, host.label), diameter: 26) {
                Task {
                    await window.actions.setPinned(false, host: host.id)
                    if model.pinnedHosts.isEmpty { isEditingPinned = false }
                }
            }
            .padding(8)
            .transition(.scale.combined(with: .opacity))
        }
    }

    @ViewBuilder private func recent(now: Date) -> some View {
        let recent = model.recentHosts
        if !recent.isEmpty {
            SectionHeader(
                model.hasConnectionHistory ? l(.homeRecent) : l(.homeRecentlyAdded),
                actionTitle: l(.homeAllHosts),
                action: { window.selection = .allHosts }
            )
            .padding(.top, 28)
            .padding(.bottom, 12)
            GlassList {
                ForEach(recent) { host in
                    HostRow(host: host, window: window, now: now)
                }
            }
        }
    }

    private var sideColumn: some View {
        VStack(spacing: 16) {
            forwardsPanel
            transfersPanel
            aiPanel
        }
    }

    private var forwardsPanel: some View {
        let forwards = model.forwards
        let enabled = forwards.filter(\.enabled).count
        return GlassCard {
            VStack(alignment: .leading, spacing: 0) {
                PanelHeader(l(.sidebarForwards), systemImage: "arrow.left.arrow.right", note: forwards.isEmpty ? nil : forwardsNote(enabled: enabled))
                    .padding(.bottom, 8)
                if forwards.isEmpty {
                    PanelEmptyState(systemImage: "arrow.left.arrow.right", title: l(.homeForwardsEmptyTitle), message: l(.homeForwardsEmptyMessage))
                        .padding(.top, 4)
                    Button { window.newForward() } label: { Text(verbatim: l(.forwardsNew)) }
                        .buttonStyle(.prism(.secondary, size: .small))
                        .padding(.top, 12)
                } else {
                    PanelRows {
                        ForEach(forwards.prefix(5)) { forward in
                            let state = ForwardStatusText(environment.sessions.forwards.state(of: forward.id), kind: forward.kind, enabled: forward.enabled, localizer: l)
                            Button { window.selection = .forwards; window.editForward(forward.id) } label: {
                                SummaryRow(
                                    forward.name,
                                    detail: state.status == .failed ? (state.detail ?? "") : ForwardFormat.route(forward, state: environment.sessions.forwards.state(of: forward.id), library: environment.library, localizer: l),
                                    systemImage: forwardSymbol(forward.kind),
                                    color: Presentation.color(tint: forward.tint, id: forward.id)
                                ) {
                                    StatusLabel(state.text, status: state.status, size: .small)
                                }
                                .help(Text(verbatim: state.detail ?? state.text))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if forwards.count > 5 {
                        Button { window.selection = .forwards } label: { Text(verbatim: l(.homeShowAllForwards, forwards.count)) }
                            .buttonStyle(.prismLink)
                            .padding(.top, 8)
                    }
                }
            }
        }
    }

    private func forwardsNote(enabled: Int) -> String {
        let active = environment.sessions.forwards.states.values.filter { if case .active = $0 { true } else { false } }.count
        return active > 0 ? l(.forwardsActiveCount, active) : l(.forwardsEnabledCount, enabled)
    }

    private var transfersPanel: some View {
        let center = environment.transfers
        let items = Array(model.transfers.reversed().prefix(4))
        return GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                PanelHeader(l(.sidebarTransfers), systemImage: "arrow.up.arrow.down", note: center.activeCount > 0 ? l(.transfersOverline, center.activeCount) : nil)
                if items.isEmpty {
                    PanelEmptyState(systemImage: "tray", title: l(.homeTransfersEmptyTitle), message: l(.homeTransfersEmptyMessage))
                } else {
                    PanelRows {
                        ForEach(items) { item in
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                let summary = center.summary(for: item.target)
                                let text = TransferRowText(item, hostName: summary.name, localizer: l, now: context.date)
                                TransferRow(
                                    fileName: item.destinationName, direction: item.direction == .upload ? .upload : .download,
                                    color: summary.color, progress: item.progress.fraction, state: text.state, detail: text.detail,
                                    trailingNote: item.state.isSettled ? nil : item.progress.fraction.map { $0.formatted(.percent.precision(.fractionLength(0)).locale(l.locale)) },
                                    style: .compact, fileSystemImage: item.isDirectory ? "folder" : "doc")
                                    .padding(.vertical, 6)
                            }
                        }
                    }
                    if model.transfers.count > items.count {
                        Button { window.selection = .transfers } label: { Text(verbatim: l(.transfersShowAll, model.transfers.count)) }
                            .buttonStyle(.prismLink)
                    }
                }
            }
        }
    }

    private var aiPanel: some View {
        let settings = environment.settings
        let center = environment.aiAccess
        let sessions = model.agentSessions
        let pending = center.approvals.pending.count
        return GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Button { window.selection = .aiAccess } label: {
                    HStack(spacing: 6) {
                        PanelHeader(l(.sidebarAgents), systemImage: "sparkles", note: sessions.isEmpty ? nil : l(.agentSessionsCount, sessions.count))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(PrismColorToken.inkTertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if pending > 0 {
                    Button { window.selection = .aiAccess } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(PrismColorToken.statusWarnRing)
                            Text(verbatim: l(.agentPendingTitle, pending))
                                .font(PrismTextStyle.bodyEmphasis.font)
                                .foregroundStyle(PrismColorToken.inkPrimary)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(PrismColorToken.inkTertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if !sessions.isEmpty {
                    PanelRows {
                        ForEach(sessions.prefix(4)) { watch in
                            let summary = AIPresentation.summary(watch, library: environment.library)
                            Button { window.show(watch.id) } label: {
                                HStack(spacing: 10) {
                                    HostTile(symbol: summary.symbol, color: summary.color, size: 22)
                                    Text(verbatim: summary.name)
                                        .font(PrismTextStyle.bodyEmphasis.font)
                                        .foregroundStyle(PrismColorToken.inkPrimary)
                                    Spacer()
                                    let waiting = !center.approvals.cards(forSession: watch.id).isEmpty
                                    StatusLabel(
                                        AIPresentation.stateText(watch, waitingForApproval: waiting, localizer: l),
                                        status: waiting ? .connecting : AIPresentation.status(watch.state), size: .small)
                                }
                                .frame(height: 34)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if sessions.count > 4 {
                        Button { window.selection = .aiAccess } label: { Text(verbatim: l(.homeShowAllSessions)) }
                            .buttonStyle(.prismLink)
                    }
                } else {
                    switch AgentsScreenModel(environment: environment).state {
                    case .off:
                        aiSetUp(PanelEmptyState(systemImage: "sparkles", title: l(.homeAIOffTitle), message: l(.homeAIOffMessage)))
                    case .serverFailed(let failure):
                        aiSetUp(PanelEmptyState(
                            systemImage: "exclamationmark.triangle", title: l(.agentServerFailedTitle),
                            message: AIPresentation.serverText(.failed(failure), enabled: true, port: settings.aiPort, localizer: l)))
                    case .waiting, .activity:
                        PanelEmptyState(systemImage: "sparkles", title: l(.homeAINoAgentsTitle), message: l(.homeAINoAgentsMessage, settings.aiPort))
                    }
                }
            }
        }
    }

    private func aiSetUp(_ reason: PanelEmptyState) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            reason
            Button {
                AgentsScreenModel(environment: environment).openSettings { openSettings() }
            } label: { Text(verbatim: l(.commonSetUp)) }
                .buttonStyle(.prism(.secondary, size: .small))
        }
    }
}

struct LayoutPicker: View {
    @Binding var layout: CollectionLayout
    @Environment(\.localizer) private var l

    var body: some View {
        Picker(selection: $layout) {
            Label { Text(verbatim: l(.layoutGrid)) } icon: { Image(systemName: "square.grid.2x2") }
                .tag(CollectionLayout.grid)
            Label { Text(verbatim: l(.layoutList)) } icon: { Image(systemName: "list.bullet") }
                .tag(CollectionLayout.list)
        } label: {
            Text(verbatim: l(.layoutLabel))
        }
        .pickerStyle(.segmented)
        .labelStyle(.iconOnly)
        .help(Text(verbatim: l(.layoutLabel)))
    }
}

extension View {
    /// Lets a pinned host be dragged onto another pinned host to change the pinned order.
    func pinnedDrop(host: HostSnapshot, actions: LibraryActions) -> some View {
        dropDestination(for: LibraryItemReference.self) { items, _ in
            let moved = items.compactMap { item -> UUID? in
                guard case .host(let id) = item, id != host.id, actions.isPinned(id) else { return nil }
                return id
            }
            guard !moved.isEmpty else { return false }
            Task {
                for id in moved { await actions.movePinned(id, before: host.id) }
            }
            return true
        }
    }
}

enum ForwardFormat {
    /// `localhost:15432 -> 10.0.6.20:5432`, `api-eu-1:8080 -> localhost:4000`, `localhost:1080 dynamic`.
    /// Pass `namesDynamicKind: false` where the kind is already shown next to the route.
    @MainActor
    /// A remote rule with port 0 shows the port the server picked while the forward is active.
    static func route(_ forward: ForwardSnapshot, state: ForwardState = .inactive, library: Library, localizer l: Localizer, namesDynamicKind: Bool = true) -> String {
        guard let rule = forward.rules.first else { return l(.forwardNoRules) }
        var listen = String(rule.listenPort)
        if rule.listenPort == 0 {
            if case .active(let ports, _) = state, let port = ports[rule.id], port != 0 {
                listen = String(port)
            } else {
                listen = l(.forwardAutoPort)
            }
        }
        let more = forward.rules.count > 1 ? " " + l(.forwardMoreRules, forward.rules.count - 1) : ""
        let bind = displayBind(rule.bindAddress)
        let destination = "\(rule.destinationHost ?? ""):\(rule.destinationPort.map(String.init) ?? "")"
        switch forward.kind {
        case .local:
            return "\(bind):\(listen) \u{2192} \(destination)" + more
        case .remote:
            return "\(forward.hostLabel):\(listen) \u{2192} \(destination)" + more
        case .dynamic:
            return "\(bind):\(listen)" + (namesDynamicKind ? " " + l(.forwardDynamicSuffix) : "") + more
        }
    }

    static func displayBind(_ address: String) -> String {
        address == "127.0.0.1" || address == "::1" ? "localhost" : address
    }
}
