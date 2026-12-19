import SwiftUI
import TermosDesign
import TermosStore

/// The navigation of the main window: screens, then all hosts and the host folders. Expanded
/// it lists rows; collapsed it is a rail of icon buttons with the same items.
///
/// The items are one focus stop; the arrow keys move the selection as in a source list.
struct SidebarView: View {
    @Bindable var model: WindowModel
    var isCollapsed = false
    @Environment(\.localizer) private var l
    @FocusState private var listFocused: Bool
    /// The list takes focus at launch without any key press. The ring shows only
    /// once the keyboard is in use: after an arrow key, or when focus comes back.
    @State private var ringArmed = false
    @State private var focusLeftOnce = false
    @State private var dropTarget: UUID?

    private var environment: AppEnvironment { model.environment }
    private var library: Library { environment.library }

    /// The item shown as selected: the terminal belongs to Sessions.
    private var current: SidebarItem { model.showsTerminal ? .sessions : model.selection }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: isCollapsed ? .center : .leading, spacing: PrismWindowLayout.sidebarRowSpacing) {
                item(.home, title: l(.sidebarHome), icon: .symbol("square.grid.2x2"))
                item(.sessions, title: l(.sidebarSessions), icon: .symbol("apple.terminal"), trailing: sessionsTrailing)
                item(.forwards, title: l(.sidebarForwards), icon: .symbol("arrow.left.arrow.right"), trailing: forwardsTrailing)
                item(.routes, title: l(.sidebarRoutes), icon: .symbol("arrow.triangle.branch"), trailing: routesTrailing)
                item(.transfers, title: l(.sidebarTransfers), icon: .symbol("arrow.up.arrow.down"), trailing: transfersTrailing)
                item(.aiAccess, title: l(.sidebarAgents), icon: .symbol("sparkles"), trailing: aiTrailing)
            }
            .padding(.horizontal, isCollapsed ? 0 : PrismWindowLayout.sidebarRowInset)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: isCollapsed ? .center : .leading)
            SidebarDivider()
            ScrollView {
                VStack(alignment: isCollapsed ? .center : .leading, spacing: PrismWindowLayout.sidebarRowSpacing) {
                    item(.allHosts, title: l(.sidebarAllHosts), icon: .symbol("square.stack.3d.up"), trailing: count(library.hosts.count))
                        .dropDestination(for: LibraryItemReference.self) { items, _ in
                            return drop(items, onFolder: nil)
                        }
                    ForEach(library.hostFolders) { folder in
                        folderItem(folder)
                    }
                    if isCollapsed {
                        SidebarRailButton(l(.sidebarNewFolder), icon: .symbol("plus"), side: SidebarRail.tile) {
                            model.newFolder(.hosts)
                        }
                    } else {
                        newFolderRow
                    }
                }
                .padding(.horizontal, isCollapsed ? 0 : PrismWindowLayout.sidebarRowInset)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: isCollapsed ? .center : .leading)
            }
            .scrollIndicators(.never)
        }
        // The focus stop sits behind the items: items inside a focused view all read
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
    }

    private var order: [SidebarItem] {
        [.home, .sessions, .forwards, .routes, .transfers, .aiAccess, .allHosts] + library.hostFolders.map { .folder($0.id) }
    }

    private func moveSelection(_ offset: Int) {
        ringArmed = true
        let items = order
        guard let index = items.firstIndex(of: current) else {
            select(.home)
            return
        }
        select(items[min(max(index + offset, 0), items.count - 1)])
    }

    /// Sessions shows the terminal when the window has tabs; every other item shows its screen.
    private func select(_ item: SidebarItem) {
        model.selection = item
        if item == .sessions {
            model.showTerminal()
        } else {
            model.showLibrary()
        }
    }

    /// Requests that wait for the user come first, then running agent sessions.
    private var aiTrailing: SidebarRow.Trailing {
        let center = environment.aiAccess
        let waiting = center.approvals.pending.count + center.sessions.waitingSessions.count
        if waiting > 0 { return .attention(waiting.formatted(.number.locale(l.locale))) }
        let active = center.sessions.sessions.count
        return active > 0 ? .live(active.formatted(.number.locale(l.locale))) : .none
    }

    @ViewBuilder
    private func item(_ item: SidebarItem, title: String, icon: SidebarRow.Icon, trailing: SidebarRow.Trailing = .none) -> some View {
        let isSelected = current == item
        let ring = ringArmed && listFocused && isSelected
        let shape = RoundedRectangle(cornerRadius: PrismRadius.sidebarItem, style: .continuous)
        Group {
            if isCollapsed {
                SidebarRailButton(title, icon: icon, badge: trailing, isSelected: isSelected, side: SidebarRail.tile) {
                    select(item)
                }
            } else {
                SidebarRow(title, icon: icon, trailing: trailing, isSelected: isSelected) {
                    select(item)
                }
            }
        }
        .focusable(false)
        .prismFocusRing(ring, in: shape)
    }

    private func folderItem(_ folder: FolderSnapshot) -> some View {
        let color = Presentation.folderColor(folder)
        let hostCount = library.hosts(in: folder.id).count
        return item(.folder(folder.id), title: folder.name, icon: .folder(.system(folder.symbol), color), trailing: count(hostCount))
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
                Button { select(.folder(folder.id)); model.newHost() } label: { Text(verbatim: l(.folderNewHostHere)) }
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
                    .background(RoundedRectangle(cornerRadius: PrismRadius.tile(22), style: .continuous).fill(PrismColorToken.hairline))
                Text(verbatim: l(.sidebarNewFolder))
                    .prismText(.sidebarItem)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                Spacer()
            }
            .padding(.leading, PrismWindowLayout.sidebarRowPadding)
            .padding(.trailing, PrismWindowLayout.sidebarRowTrailing)
            .frame(height: PrismWindowLayout.sidebarRow)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(Text(verbatim: l(.sidebarNewFolder)))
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
        if running > 0 { return .live(running.formatted(.number.locale(l.locale))) }
        return count(library.forwards.count)
    }

    private var routesTrailing: SidebarRow.Trailing {
        let routing = environment.routing
        if routing.access == .on {
            let applied = routing.statuses.values.filter { if case .applied = $0 { true } else { false } }.count
            if applied > 0 { return .live(applied.formatted(.number.locale(l.locale))) }
        }
        return count(library.routes.count)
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

/// A hairline between groups of the sidebar.
private struct SidebarDivider: View {
    var body: some View {
        PrismHairline().padding(.horizontal, PrismSpacing.s12)
    }
}

/// The expanded sidebar: a glass panel with the window buttons and the app name in its header
/// row, the navigation, and Settings and Collapse sidebar at the bottom.
struct SidebarPanel: View {
    static let width: CGFloat = 240

    @Bindable var model: WindowModel
    let preservesTopSafeArea: Bool

    var body: some View {
        GlassPanel(padding: 0) {
            VStack(spacing: 0) {
                header
                SidebarDivider()
                SidebarView(model: model)
                SidebarDivider()
                SidebarFooter(model: model)
            }
        }
        .frame(width: Self.width)
        .padding(PrismWindowLayout.gap)
        .ignoresSafeArea(.container, edges: preservesTopSafeArea ? .bottom : [.top, .bottom])
    }

    /// The window buttons sit at the leading end of this row, placed by AppKit.
    private var header: some View {
        HStack {
            Spacer()
            Text(verbatim: "Termos")
                .font(.system(size: 15, weight: .bold))
                .tracking(-0.15)
                .foregroundStyle(PrismColorToken.inkPrimary)
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.horizontal, PrismSpacing.s16)
        .frame(height: PrismWindowLayout.barHeight)
        .background(BarDragArea())
    }
}

/// The last group of the sidebar: Settings, then Collapse or Expand sidebar as the very last
/// item. Both are actions drawn as sidebar items, so neither ever shows the selected state.
struct SidebarFooter: View {
    @Bindable var model: WindowModel
    var isCollapsed = false
    @Environment(\.localizer) private var l
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: isCollapsed ? .center : .leading, spacing: PrismWindowLayout.sidebarRowSpacing) {
            item(l(.sidebarSettings), symbol: "gearshape") { openSettings() }
            if isCollapsed {
                item(l(.sidebarExpand), symbol: "sidebar.leading") { model.showsSidebar = true }
            } else {
                item(l(.sidebarCollapse), symbol: "sidebar.leading") { model.showsSidebar = false }
            }
        }
        .padding(.horizontal, isCollapsed ? 0 : PrismWindowLayout.sidebarRowInset)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: isCollapsed ? .center : .leading)
    }

    @ViewBuilder
    private func item(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        if isCollapsed {
            SidebarRailButton(title, icon: .symbol(symbol), side: SidebarRail.tile, action: action)
        } else {
            SidebarRow(title, icon: .symbol(symbol), action: action)
        }
    }
}

/// The collapsed sidebar: a rail of icon buttons under the logo, all centered on the middle of
/// the rail. The pointer over the logo or keyboard focus on it shows the window buttons in a box
/// over the logo, see `WindowButtonsBoxState`.
struct SidebarRail: View {
    static let width = PrismWindowLayout.railWidth
    static let tile = PrismWindowLayout.railItem
    static let logoRegionIdentifier = "termos.railLogo"

    @Bindable var model: WindowModel
    /// Full screen keeps the system window buttons, so the logo shows no box.
    let isFullScreen: Bool
    let buttonsBox: WindowButtonsBox
    @FocusState private var logoFocused: Bool
    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        GlassPanel(padding: 0) {
            VStack(spacing: 0) {
                logo
                SidebarDivider()
                SidebarView(model: model, isCollapsed: true)
                SidebarDivider()
                SidebarFooter(model: model, isCollapsed: true)
            }
        }
        .frame(width: Self.width)
        .padding(PrismWindowLayout.gap)
        .ignoresSafeArea(.container, edges: isFullScreen ? .bottom : [.top, .bottom])
        .onChange(of: logoFocused) { _, focused in send(focused ? .focusGained : .focusLost) }
        .onDisappear { buttonsBox.send(.reset) }
    }

    /// The logo tile has the size of an item icon and one inset from the top, the sides and the
    /// divider under it. The box
    /// with the window buttons covers it while shown, so it fades out under the box.
    private var logo: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.tile(PrismWindowLayout.railLogo), style: .continuous)
        return BrandMark(size: PrismWindowLayout.railLogo, tileColor: PrismColorToken.accentMark.rgba(in: appearance))
            .opacity(buttonsBox.isShown ? 0 : 1)
            .animation(.easeInOut(duration: WindowButtonsVisibility.fadeDuration), value: buttonsBox.isShown)
            .prismFocusRing(logoFocused && !buttonsBox.isShown, in: shape)
            .contentShape(shape)
            .focusable(interactions: .activate)
            .focused($logoFocused)
            .focusEffectDisabled()
            .onKeyPress(.escape) {
                guard buttonsBox.isShown else { return .ignored }
                send(.escape)
                return .handled
            }
            .accessibilityLabel(Text(verbatim: "Termos"))
            .background {
                PointerRegion(identifier: Self.logoRegionIdentifier) { inside in
                    if inside { send(.pointerEnteredLogo) }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: PrismWindowLayout.railWidth)
            .background(BarDragArea())
    }

    private func send(_ event: WindowButtonsBoxState.Event) {
        if !isFullScreen { buttonsBox.send(event) }
    }
}
