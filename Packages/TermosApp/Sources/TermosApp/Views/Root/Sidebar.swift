import SwiftUI
import TermosDesign
import TermosStore

/// The row list is one focus stop; the arrow keys move the selection as in a source list.
struct SidebarView: View {
    @Bindable var model: WindowModel
    @Environment(\.localizer) private var l
    @Environment(\.openSettings) private var openSettings
    @FocusState private var listFocused: Bool
    /// The list takes focus at launch without any key press. The ring shows only
    /// once the keyboard is in use: after an arrow key, or when focus comes back.
    @State private var ringArmed = false
    @State private var focusLeftOnce = false
    @State private var dropTarget: UUID?

    private var environment: AppEnvironment { model.environment }
    private var library: Library { environment.library }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    row(.home, title: l(.sidebarHome), icon: .symbol("square.grid.2x2"))
                    row(.sessions, title: l(.sidebarSessions), icon: .symbol("apple.terminal"), trailing: sessionsTrailing)
                    row(.forwards, title: l(.sidebarForwards), icon: .symbol("arrow.left.arrow.right"), trailing: forwardsTrailing)
                    row(.routes, title: l(.sidebarRoutes), icon: .symbol("arrow.triangle.branch"), trailing: routesTrailing)
                    row(.transfers, title: l(.sidebarTransfers), icon: .symbol("arrow.up.arrow.down"), trailing: transfersTrailing)
                    row(.aiAccess, title: l(.sidebarAIAccess), icon: .symbol("sparkles"), trailing: aiTrailing)
                    SidebarSectionHeader(l(.sidebarFolders))
                    row(.allHosts, title: l(.sidebarAllHosts), icon: .symbol("square.stack.3d.up"), trailing: count(library.hosts.count))
                        .dropDestination(for: LibraryItemReference.self) { items, _ in
                            return drop(items, onFolder: nil)
                        }
                    ForEach(library.hostFolders) { folder in
                        folderRow(folder)
                    }
                    newFolderRow
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }
            .scrollIndicators(.never)
            // The focus stop sits behind the rows: rows inside a focused view all read
            // isFocused as true and would each draw a focus ring.
            .background {
                Color.clear
                    .focusable()
                    .focused($listFocused)
                    .focusEffectDisabled()
                    .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
                    .onKeyPress(.downArrow) { moveSelection(1); return .handled }
                    .onChange(of: listFocused) { _, focused in
                        if !focused { focusLeftOnce = true } else if focusLeftOnce { ringArmed = true }
                    }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: l(.sidebarAccessibilityLabel)))
            footer
        }
    }

    private var order: [SidebarItem] {
        [.home, .sessions, .forwards, .routes, .transfers, .aiAccess, .allHosts] + library.hostFolders.map { .folder($0.id) }
    }

    private func moveSelection(_ offset: Int) {
        ringArmed = true
        let items = order
        guard let index = items.firstIndex(of: model.selection) else {
            model.selection = .home
            return
        }
        let next = min(max(index + offset, 0), items.count - 1)
        model.selection = items[next]
    }

    /// Requests that wait for the user come first, then running agent sessions.
    private var aiTrailing: SidebarRow.Trailing {
        let center = environment.aiAccess
        let waiting = center.approvals.pending.count + center.sessions.waitingSessions.count
        if waiting > 0 { return .attention(waiting.formatted(.number.locale(l.locale))) }
        let active = center.sessions.sessions.count
        return active > 0 ? .live(active.formatted(.number.locale(l.locale))) : .none
    }

    private func row(_ item: SidebarItem, title: String, icon: SidebarRow.Icon, trailing: SidebarRow.Trailing = .none) -> some View {
        SidebarRow(title, icon: icon, trailing: trailing, isSelected: model.selection == item) {
            model.selection = item
        }
        .focusable(false)
        .prismFocusRing(ringArmed && listFocused && model.selection == item, in: RoundedRectangle(cornerRadius: PrismRadius.sidebarItem, style: .continuous))
    }

    private func folderRow(_ folder: FolderSnapshot) -> some View {
        let color = Presentation.folderColor(folder)
        let hostCount = library.hosts(in: folder.id).count
        return row(.folder(folder.id), title: folder.name, icon: .folder(.system(folder.symbol), color), trailing: count(hostCount))
            .overlay {
                if dropTarget == folder.id {
                    RoundedRectangle(cornerRadius: PrismRadius.sidebarItem, style: .continuous)
                        .strokeBorder(PrismColorToken.accent, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .draggable(LibraryItemReference.folder(folder.id))
            .dropDestination(for: LibraryItemReference.self) { items, _ in
                drop(items, onFolder: folder.id)
            } isTargeted: { targeted in
                dropTarget = targeted ? folder.id : (dropTarget == folder.id ? nil : dropTarget)
            }
            .contextMenu {
                Button { model.editFolder(folder.id) } label: { Text(verbatim: l(.folderEdit)) }
                Button { model.selection = .folder(folder.id); model.newHost() } label: { Text(verbatim: l(.folderNewHostHere)) }
                Divider()
                Button { Task { await model.actions.stepFolder(folder.id, by: -1, kind: .hosts) } } label: { Text(verbatim: l(.commonMoveUp)) }
                    .disabled(library.hostFolders.first?.id == folder.id)
                Button { Task { await model.actions.stepFolder(folder.id, by: 1, kind: .hosts) } } label: { Text(verbatim: l(.commonMoveDown)) }
                    .disabled(library.hostFolders.last?.id == folder.id)
                Divider()
                Button(role: .destructive) { model.pendingDeletion = .folder(folder) } label: { Text(verbatim: l(.folderDelete)) }
            }
            .accessibilityAction(named: Text(verbatim: l(.folderEdit))) { model.editFolder(folder.id) }
    }

    private var newFolderRow: some View {
        Button { model.newFolder(.hosts) } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(PrismColorToken.hairline))
                Text(verbatim: l(.sidebarNewFolder))
                    .prismText(.sidebarItem)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(Text(verbatim: l(.sidebarNewFolder)))
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            HStack(spacing: 10) {
                BrandMark(size: 28)
                    .accessibilityHidden(true)
                Text(verbatim: "Termos")
                    .font(.system(size: 14, weight: .bold))
                    .tracking(-0.14)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Spacer()
                PrismIconButton(systemImage: "gearshape", accessibilityLabel: l(.sidebarSettings), style: .toolbar, diameter: 26) {
                    openSettings()
                }
                .help(Text(verbatim: l(.sidebarSettings)))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
    }

    private func count(_ value: Int) -> SidebarRow.Trailing {
        value == 0 ? .none : .count(value.formatted(.number.locale(l.locale)))
    }

    private var sessionsTrailing: SidebarRow.Trailing {
        let center = environment.sessions
        let live = center.liveHandles.count
        if live > 0 { return .live(live.formatted(.number.locale(l.locale))) }
        return count(center.handles.count)
    }

    private var forwardsTrailing: SidebarRow.Trailing {
        let running = environment.sessions.forwards.states.values.filter { if case .active = $0 { true } else { false } }.count
        if running > 0 { return .count(l(.forwardsActiveCount, running)) }
        let enabled = library.forwards.filter(\.enabled).count
        return enabled == 0 ? count(library.forwards.count) : .count(l(.forwardsEnabledCount, enabled))
    }

    /// Applied routes while routes are on, else the enabled ones.
    private var routesTrailing: SidebarRow.Trailing {
        let routing = environment.routing
        if routing.access == .on {
            let applied = routing.statuses.values.filter { if case .applied = $0 { true } else { false } }.count
            return applied > 0 ? .live(applied.formatted(.number.locale(l.locale))) : .none
        }
        return count(library.routes.filter(\.enabled).count)
    }

    private var transfersTrailing: SidebarRow.Trailing {
        let active = environment.transfers.activeCount
        return active > 0 ? .live(active.formatted(.number.locale(l.locale))) : .none
    }

    private func drop(_ items: [LibraryItemReference], onFolder folder: UUID?) -> Bool {
        var handled = false
        for item in items {
            switch item {
            case .host(let id):
                handled = true
                Task { await model.actions.moveHost(id, toFolder: folder) }
            case .folder(let id):
                guard let folder, id != folder else { continue }
                handled = true
                Task { await model.actions.moveFolder(id, before: folder, kind: .hosts) }
            case .forward:
                continue
            }
        }
        return handled
    }
}

/// The sidebar as a glass panel inset from the window edge, over the window backdrop.
struct SidebarPanel: View {
    static let width: CGFloat = 240
    static let inset = PrismRadius.windowPanelInset
    /// Leaves room for the window buttons, which sit inside the panel.
    private static let headerHeight: CGFloat = 44

    @Bindable var model: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        GlassPanel(padding: 0) {
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    PrismIconButton(systemImage: "sidebar.leading", accessibilityLabel: l(.menuHideSidebar), style: .toolbar, diameter: 28) {
                        model.showsSidebar = false
                    }
                    .help(Text(verbatim: l(.menuHideSidebar)))
                }
                .padding(.horizontal, 10)
                .frame(height: Self.headerHeight)
                SidebarView(model: model)
            }
        }
        .frame(width: Self.width)
        .padding(Self.inset)
        .ignoresSafeArea(.container, edges: [.top, .bottom])
    }
}
