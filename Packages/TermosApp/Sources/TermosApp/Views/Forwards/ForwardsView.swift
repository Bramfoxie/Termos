import SwiftUI
import TermosDesign
import TermosSession
import TermosStore

/// Saved port forwards grouped by folder, with a kind filter. Enabling a forward stores the
/// intent; the forward controller decides when it runs.
struct ForwardsView: View {
    @Bindable var window: WindowModel
    @State private var model: ForwardsViewModel
    @Environment(\.localizer) private var l

    init(window: WindowModel) {
        self.window = window
        _model = State(initialValue: ForwardsViewModel(environment: window.environment))
    }

    private var environment: AppEnvironment { window.environment }

    var body: some View {
        ScreenScaffold {
            topBar
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    StorageWarningBanner().padding(.bottom, 16)
                    if environment.library.hosts.isEmpty {
                        emptyState(title: l(.forwardsNoHostsTitle), message: l(.forwardsNoHostsMessage), action: l(.toolbarNewHost)) { window.newHost() }
                    } else if environment.library.forwards.isEmpty {
                        emptyState(title: l(.forwardsEmptyTitle), message: l(.forwardsEmptyMessage), action: l(.forwardsNew)) { window.newForward() }
                    } else {
                        sections
                    }
                }
                .screenContentInsets()
            }
        }
        .background(WindowBackdrop(colors: [.teal, .blue, .violet], intensity: 0.8))
    }

    /// The kind filter at the leading end; New forward with its menu at the trailing end.
    private var topBar: some View {
        TopBar { presentation in
            filterControl(presentation)
        } trailing: { presentation in
            HStack(spacing: PrismSpacing.s4) {
                HeaderActionButton(
                    title: l(.forwardsNew), systemImage: "plus", presentation: presentation, tooltip: l(.forwardsNewHelp)
                ) { window.newForward() }
                ToolbarMenuButton(accessibilityLabel: l(.forwardsNewFolder), size: PrismWindowLayout.barControl) {
                    Button { window.newFolder(.forwards) } label: { Text(verbatim: l(.forwardsNewFolder)) }
                }
            }
            .disabled(environment.library.hosts.isEmpty)
        }
    }

    @ViewBuilder private func filterControl(_ presentation: HeaderActionsPresentation) -> some View {
        if !environment.library.forwards.isEmpty {
            if presentation == .expanded {
                PrismSegmentedControl(selection: $model.filter, segments: ForwardsViewModel.Filter.allCases.map { filter in
                    PrismSegment(filter, title: filterTitle(filter))
                }, size: PrismWindowLayout.barControl)
                .fixedSize()
            } else {
                ToolbarMenuButton(
                    accessibilityLabel: filterTitle(model.filter),
                    systemImage: "line.3.horizontal.decrease",
                    title: presentation == .icons || presentation == .overflow ? nil : filterTitle(model.filter),
                    size: PrismWindowLayout.barControl
                ) {
                    Picker(selection: $model.filter) {
                        ForEach(ForwardsViewModel.Filter.allCases) { filter in
                            Text(verbatim: filterTitle(filter)).tag(filter)
                        }
                    } label: { EmptyView() }
                    .pickerStyle(.inline)
                }
            }
        }
    }

    private func filterTitle(_ filter: ForwardsViewModel.Filter) -> String {
        switch filter {
        case .all: l(.forwardsFilterAll, model.count(.all))
        case .local: l(.forwardsFilterLocal)
        case .remote: l(.forwardsFilterRemote)
        case .dynamic: l(.forwardsFilterDynamic)
        }
    }

    @ViewBuilder
    private var sections: some View {
        let sections = model.sections
        if model.filtered.isEmpty {
            ServiceEmptyCard(systemImage: "line.3.horizontal.decrease", title: l(.forwardsNoMatchTitle), message: l(.forwardsNoMatchMessage)) {
                EmptyView()
            }
            .padding(.bottom, 20)
        }
        VStack(alignment: .leading, spacing: 24) {
            ForEach(sections) { section in
                ForwardSection(section: section, window: window, showsHeader: sections.count > 1 || section.folder != nil)
            }
        }
    }

    private func emptyState(title: String, message: String, action: String, perform: @escaping () -> Void) -> some View {
        ServiceEmptyCard(systemImage: "arrow.left.arrow.right", title: title, message: message) {
            Button(action: perform) { Text(verbatim: action) }
                .buttonStyle(.prismPrimary)
        }
    }
}

/// One folder of forwards, or the forwards without a folder. The header takes dropped forwards.
private struct ForwardSection: View {
    let section: ForwardsViewModel.Section
    let window: WindowModel
    let showsHeader: Bool
    @State private var isTargeted = false
    @Environment(\.localizer) private var l

    var body: some View {
        let scope = section.forwards.map(\.id)
        VStack(alignment: .leading, spacing: 10) {
            if showsHeader {
                HStack(spacing: 10) {
                    if let folder = section.folder {
                        FolderBadge(symbol: .system(folder.symbol), color: Presentation.folderColor(folder), size: 22)
                        Text(verbatim: folder.name).prismText(.sectionHead).foregroundStyle(PrismColorToken.inkPrimary)
                    } else {
                        Text(verbatim: l(.forwardsUnfiled)).prismText(.sectionHead).foregroundStyle(PrismColorToken.inkPrimary)
                    }
                    Text(verbatim: "\(section.forwards.count)")
                        .font(PrismTextStyle.caption.font.monospacedDigit())
                        .foregroundStyle(PrismColorToken.inkTertiary)
                    Spacer()
                    if let folder = section.folder {
                        Menu {
                            Button { window.editFolder(folder.id) } label: { Text(verbatim: l(.folderEdit)) }
                            Button(role: .destructive) { window.pendingDeletion = .folder(folder) } label: { Text(verbatim: l(.folderDelete)) }
                        } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .accessibilityLabel(Text(verbatim: l(.folderActions, folder.name)))
                    }
                }
                .padding(PrismSpacing.s4)
                .background {
                    RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous)
                        .fill(isTargeted ? AnyShapeStyle(PrismColorToken.accentSoft) : AnyShapeStyle(Color.clear))
                }
                .padding(.horizontal, -PrismSpacing.s4)
                .dropDestination(for: LibraryItemReference.self) { items, _ in
                    var moved = false
                    for case .forward(let id) in items {
                        moved = true
                        Task { await window.actions.moveForward(id, toFolder: section.folder?.id) }
                    }
                    return moved
                } isTargeted: { isTargeted = $0 }
                .accessibilityAddTraits(.isHeader)
            }
            if section.forwards.isEmpty {
                Text(verbatim: l(.forwardsFolderEmpty))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background {
                        RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
                            .strokeBorder(PrismColorToken.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    }
            }
            ForEach(section.forwards) { forward in
                ForwardCard(forward: forward, window: window, reorderScope: scope)
            }
        }
    }
}

private struct ForwardCard: View {
    let forward: ForwardSnapshot
    let window: WindowModel
    let reorderScope: [UUID]
    @State private var isTargeted = false
    @State private var isReviewing = false
    @Environment(\.localizer) private var l

    var body: some View {
        let environment = window.environment
        let engine = environment.sessions.forwards
        let runtime = engine.state(of: forward.id)
        let state = ForwardStatusText(runtime, kind: forward.kind, enabled: forward.enabled, localizer: l)
        let exposed = ForwardEngine.exposesBeyondLoopback(forward)
        let color = Presentation.color(tint: forward.tint, id: forward.id)
        let isSelected = window.forwardEditor?.forwardID == forward.id
        let enabled = Binding(
            get: { forward.enabled },
            set: { value in Task { await window.actions.setForwardEnabled(value, forward: forward.id) } }
        )
        let route = ForwardFormat.route(forward, state: runtime, library: environment.library, localizer: l, namesDynamicKind: false)
        ServiceRowCard(
            symbol: .system(forwardSymbol(forward.kind)),
            tint: color,
            title: forward.name,
            subtitle: l.forwardKindName(forward.kind) + " \u{00B7} " + route,
            isSelected: isSelected
        ) {
            if let detail = state.detail {
                Text(verbatim: detail)
                    .prismText(.caption)
                    .foregroundStyle(state.status == .failed ? PrismColorToken.statusBadText : PrismColorToken.inkTertiary)
                    .lineLimit(2)
            }
            if exposed {
                Label { Text(verbatim: l(.forwardExposed)) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .prismText(.caption)
                    .foregroundStyle(PrismColorToken.statusWarnText)
                    .help(Text(verbatim: l(.forwardExposedHelp, forward.rules.first?.bindAddress ?? "")))
            }
        } actions: {
            if forward.rulesCorrupt {
                StatusLabel(l(.forwardRulesDamaged), status: .failed, size: .small)
            } else {
                StatusLabel(state.text, status: state.status, size: .small)
            }
            if case .waitingForUser = runtime {
                Button { isReviewing = true } label: { Text(verbatim: l(.forwardAnswer)) }
                    .buttonStyle(.prism(.primary, size: .small))
            } else if case .failed = runtime, forward.enabled {
                Button { engine.retry(forward.id) } label: { Text(verbatim: l(.forwardRetry)) }
                    .buttonStyle(.prism(.secondary, size: .small))
            }
            Toggle(isOn: enabled) { EmptyView() }
                .toggleStyle(PrismSwitchToggleStyle())
                .fixedSize()
                .accessibilityLabel(Text(verbatim: l(.forwardEnableNamed, forward.name)))
        }
        .overlay(alignment: .top) {
            if isTargeted {
                Capsule().fill(PrismColorToken.accent).frame(height: 3).offset(y: -7).allowsHitTesting(false)
            }
        }
        .onTapGesture { window.editForward(forward.id) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text(verbatim: l(.forwardEditHint)))
        .contextMenu { ForwardContextMenu(forward: forward, window: window) }
        .draggable(LibraryItemReference.forward(forward.id)) {
            Text(verbatim: forward.name)
                .font(PrismTextStyle.bodyEmphasis.font)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .prismGlass(in: Capsule(), level: .strong)
        }
        .dropDestination(for: LibraryItemReference.self) { items, _ in
            var moved = false
            for case .forward(let id) in items where id != forward.id {
                moved = true
                Task {
                    if window.environment.library.forwards.first(where: { $0.id == id })?.folderID != forward.folderID {
                        await window.actions.moveForward(id, toFolder: forward.folderID)
                    }
                    await window.actions.moveForward(id, before: forward.id, visible: reorderScope + [id])
                }
            }
            return moved
        } isTargeted: { isTargeted = $0 }
        .accessibilityAction(named: Text(verbatim: forward.enabled ? l(.forwardDisable) : l(.forwardEnable))) {
            enabled.wrappedValue.toggle()
        }
        .accessibilityAction(named: Text(verbatim: l(.forwardDelete))) { window.pendingDeletion = .forward(forward) }
        .sheet(isPresented: $isReviewing) {
            ForwardPromptSheet(forward: forward, window: window)
        }
    }
}

/// The question a starting forward asks, such as an unknown host key.
private struct ForwardPromptSheet: View {
    let forward: ForwardSnapshot
    let window: WindowModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.localizer) private var l

    var body: some View {
        let engine = window.environment.sessions.forwards
        let host = window.environment.library.host(forward.hostID)
        let summary = host.map { Presentation.summary(for: $0, library: window.environment.library) }
            ?? HostSummary(id: forward.id.uuidString, name: forward.hostLabel, address: forward.hostLabel, symbol: .rack, color: .slate)
        Group {
            if case .waitingForUser(let prompt) = engine.state(of: forward.id) {
                SessionPromptCard(prompt: prompt, host: summary, secretRejected: false) { answer in
                    engine.answer(answer, to: prompt, for: forward.id)
                }
            } else {
                Color.clear.frame(width: 1, height: 1).onAppear { dismiss() }
            }
        }
        .padding(8)
        .presentationBackground(.clear)
        .accessibilityLabel(Text(verbatim: l(.forwardPromptTitle, forward.name)))
    }
}

private struct ForwardContextMenu: View {
    let forward: ForwardSnapshot
    let window: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        Button { window.editForward(forward.id) } label: { Text(verbatim: l(.forwardEdit)) }
        Button {
            Task { await window.actions.setForwardEnabled(!forward.enabled, forward: forward.id) }
        } label: { Text(verbatim: forward.enabled ? l(.forwardDisable) : l(.forwardEnable)) }
        Button {
            Task { await window.actions.duplicateForward(forward, name: l(.hostCopyName, forward.name)) }
        } label: { Text(verbatim: l(.forwardDuplicate)) }
        Menu {
            Button { Task { await window.actions.moveForward(forward.id, toFolder: nil) } } label: { Text(verbatim: l(.forwardsUnfiled)) }
                .disabled(forward.folderID == nil)
            Divider()
            ForEach(window.environment.library.forwardFolders) { folder in
                Button { Task { await window.actions.moveForward(forward.id, toFolder: folder.id) } } label: { Text(verbatim: folder.name) }
                    .disabled(forward.folderID == folder.id)
            }
            Divider()
            Button { window.newFolder(.forwards) } label: { Text(verbatim: l(.forwardsNewFolder)) }
        } label: { Text(verbatim: l(.hostMoveToFolder)) }
        Divider()
        Button(role: .destructive) { window.pendingDeletion = .forward(forward) } label: { Text(verbatim: l(.forwardDelete)) }
    }
}
