import SwiftUI
import TermosDesign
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
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                StorageWarningBanner().padding(.bottom, 16)
                ScreenHeader(overline: l(.forwardsEnabledOverline, model.enabledCount), title: l(.sidebarForwards)) {
                    if !environment.library.forwards.isEmpty {
                        PrismSegmentedControl(selection: $model.filter, segments: ForwardsViewModel.Filter.allCases.map { filter in
                            PrismSegment(filter, title: filterTitle(filter))
                        })
                        .fixedSize()
                    }
                }
                .padding(.bottom, 20)
                if environment.library.hosts.isEmpty {
                    emptyState(title: l(.forwardsNoHostsTitle), message: l(.forwardsNoHostsMessage), action: l(.toolbarNewHost)) { window.newHost() }
                } else if environment.library.forwards.isEmpty {
                    emptyState(title: l(.forwardsEmptyTitle), message: l(.forwardsEmptyMessage), action: l(.forwardsNew)) { window.newForward() }
                } else {
                    sections
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(WindowBackdrop(colors: [.teal, .blue, .violet], intensity: 0.8))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { window.newFolder(.forwards) } label: { Text(verbatim: l(.forwardsNewFolder)) }
                } label: {
                    Label { Text(verbatim: l(.forwardsNew)) } icon: { Image(systemName: "plus") }
                        .labelStyle(.titleAndIcon)
                } primaryAction: {
                    window.newForward()
                }
                .disabled(environment.library.hosts.isEmpty)
                .help(Text(verbatim: l(.forwardsNewHelp)))
            }
        }
    }

    private func filterTitle(_ filter: ForwardsViewModel.Filter) -> String {
        switch filter {
        case .all: l(.forwardsFilterAll, model.count(.all))
        case .local: l(.forwardKindLocal)
        case .remote: l(.forwardKindRemote)
        case .dynamic: l(.forwardKindDynamic)
        }
    }

    @ViewBuilder
    private var sections: some View {
        let sections = model.sections
        if model.filtered.isEmpty {
            GlassCard(padding: 14) {
                PanelEmptyState(systemImage: "line.3.horizontal.decrease", title: l(.forwardsNoMatchTitle), message: l(.forwardsNoMatchMessage))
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
        GlassCard(padding: 28) {
            VStack(spacing: 14) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .prismText(.sectionHead)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Text(verbatim: message)
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Button(action: perform) { Text(verbatim: action) }
                    .buttonStyle(.prismPrimary)
            }
            .frame(maxWidth: .infinity)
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
        let environment = window.environment
        let scope = section.forwards.map(\.id)
        VStack(alignment: .leading, spacing: 10) {
            if showsHeader {
                HStack(spacing: 10) {
                    if let folder = section.folder {
                        FolderBadge(symbol: .system(folder.symbol), color: Presentation.folderColor(folder, decorations: environment.decorations), size: 22)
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
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isTargeted ? AnyShapeStyle(PrismColorToken.accentSoft) : AnyShapeStyle(Color.clear))
                }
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
    @Environment(\.localizer) private var l

    var body: some View {
        let environment = window.environment
        let color = Presentation.color(tint: forward.tint, id: forward.id)
        let isSelected = window.forwardEditor?.forwardID == forward.id
        let enabled = Binding(
            get: { forward.enabled },
            set: { value in Task { await window.actions.setForwardEnabled(value, forward: forward.id) } }
        )
        HStack(spacing: 14) {
            Image(systemName: forwardSymbol(forward.kind))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(color.color)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(color.wash(0.16)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: forward.name)
                    .prismText(.cardTitle)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                Text(verbatim: l.forwardKindName(forward.kind) + " \u{00B7} " + ForwardFormat.route(forward, library: environment.library, localizer: l, namesDynamicKind: false))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            if forward.rulesCorrupt {
                StatusLabel(l(.forwardRulesDamaged), status: .failed, size: .small)
            } else {
                StatusLabel(stateText, status: .idle, size: .small)
            }
            Toggle(isOn: enabled) { EmptyView() }
                .toggleStyle(PrismSwitchToggleStyle())
                .fixedSize()
                .accessibilityLabel(Text(verbatim: l(.forwardEnableNamed, forward.name)))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 64)
        .background {
            RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
                .fill(PrismColorToken.glassFill)
        }
        .overlay {
            RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
                .strokeBorder(isSelected ? AnyShapeStyle(PrismColorToken.accent) : AnyShapeStyle(PrismColorToken.rimSoft), lineWidth: isSelected ? 1.5 : 0.5)
        }
        .overlay(alignment: .top) {
            if isTargeted {
                Capsule().fill(PrismColorToken.accent).frame(height: 3).offset(y: -7).allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous))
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
    }

    private var stateText: String {
        switch window.environment.forwardController.state(of: forward.id) {
        case .inactive: forward.enabled ? l(.forwardIntentOn) : l(.forwardIntentOff)
        case .starting: l(.forwardStateStarting)
        case .active: l(.forwardStateRunning)
        case .failed(let message): message
        }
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
