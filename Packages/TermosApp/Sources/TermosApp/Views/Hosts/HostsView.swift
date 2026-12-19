import SwiftUI
import TermosDesign
import TermosStore

/// The hosts of one folder, or all hosts: search, sort, grid or list, reorder by dragging. A
/// folder with sections shows its hosts without a section first, then each section under its
/// heading.
struct HostsView: View {
    @Bindable var window: WindowModel
    @State private var model: HostsViewModel
    @FocusState private var searchFocused: Bool
    @Environment(\.localizer) private var l

    init(window: WindowModel, folder: UUID?) {
        self.init(window: window, model: HostsViewModel(folder: folder, environment: window.environment))
    }

    init(window: WindowModel, model: HostsViewModel) {
        self.window = window
        _model = State(initialValue: model)
    }

    private var environment: AppEnvironment { window.environment }

    var body: some View {
        let hosts = model.visibleHosts
        let scope = model.canReorder ? hosts.map(\.id) : nil
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header.padding(.bottom, 20)
                StorageWarningBanner().padding(.bottom, 16)
                if model.members.isEmpty && !model.showsSections {
                    emptyFolder
                    if model.folderID != nil {
                        NewSectionButton(model: model, window: window).padding(.top, PrismSpacing.s16)
                    }
                } else if hosts.isEmpty && (model.isSearching || !model.showsSections) {
                    ServiceEmptyCard(systemImage: "magnifyingglass", title: l(.hostsNoMatchTitle), message: l(.hostsNoMatchMessage, model.searchText)) {
                        EmptyView()
                    }
                } else if model.showsSections, let folderID = model.folderID {
                    TimelineView(.everyMinute) { context in
                        sectioned(folderID: folderID, now: context.date)
                    }
                } else {
                    TimelineView(.everyMinute) { context in
                        if environment.settings.homeLayout == .grid {
                            HostTileGrid(minimumColumnWidth: 190) {
                                ForEach(hosts) { host in
                                    HostCard(host: host, window: window, reorderScope: scope, now: context.date)
                                }
                            }
                        } else {
                            GlassList {
                                ForEach(hosts) { host in
                                    HostRow(host: host, window: window, reorderScope: scope, now: context.date)
                                }
                            }
                        }
                    }
                    if model.folderID != nil && !model.isSearching {
                        NewSectionButton(model: model, window: window).padding(.top, PrismSpacing.s16)
                    }
                }
            }
            .pageInsets()
        }
        .background(WindowBackdrop(colors: folderColor.map { [$0] } ?? [.violet, .teal], intensity: 0.8))
    }

    private func sectioned(folderID: UUID, now: Date) -> some View {
        VStack(alignment: .leading, spacing: PrismSpacing.s24) {
            ForEach(model.groups) { group in
                VStack(alignment: .leading, spacing: PrismSpacing.s12) {
                    if let section = group.section {
                        SectionHeading(group: group, section: section, folderID: folderID, model: model, window: window)
                    }
                    if let section = group.section, !group.isCollapsed, group.hosts.isEmpty {
                        EmptySectionDropArea(section: section, folderID: folderID, window: window)
                    } else if !group.hosts.isEmpty {
                        hostList(group.hosts, now: now)
                    }
                }
            }
            if !model.isSearching {
                NewSectionButton(model: model, window: window)
            }
        }
    }

    @ViewBuilder
    private func hostList(_ hosts: [HostSnapshot], now: Date) -> some View {
        let scope = model.canReorder ? hosts.map(\.id) : nil
        if environment.settings.homeLayout == .grid {
            HostTileGrid(minimumColumnWidth: 190) {
                ForEach(hosts) { host in
                    HostCard(host: host, window: window, reorderScope: scope, takesSectionDrops: true, now: now)
                }
            }
        } else {
            GlassList {
                ForEach(hosts) { host in
                    HostRow(host: host, window: window, reorderScope: scope, takesSectionDrops: true, now: now)
                }
            }
        }
    }

    private var folderColor: HostColor? {
        model.folder.map { Presentation.folderColor($0) }
    }

    private var header: some View {
        ScreenHeader(
            overline: l(.hostsCount, model.members.count),
            title: model.folder?.name ?? l(.sidebarAllHosts),
            folderBadge: folderBadge
        ) { presentation in
            HStack(spacing: 8) {
                if presentation == .expanded {
                    PrismSearchField(text: $model.searchText, prompt: l(.hostsSearchShortPrompt), clearLabel: l(.commonClear), focus: $searchFocused)
                        .frame(width: 140)
                        .help(Text(verbatim: l(.hostsSearchPrompt)))
                        .onChange(of: window.searchFocusRequest) { _, _ in searchFocused = true }
                } else {
                    CompactHostSearch(text: $model.searchText, focusRequest: window.searchFocusRequest)
                }
                sortMenu
                LayoutPicker(layout: Bindable(environment.settings).homeLayout)
                    .fixedSize()
                if let folder = model.folder {
                    ToolbarMenuButton(accessibilityLabel: l(.folderActions, folder.name), systemImage: "ellipsis") {
                        Button { window.editFolder(folder.id) } label: { Text(verbatim: l(.folderEdit)) }
                        Button {
                            Task { await model.newSection(title: l(.sectionNew), actions: window.actions) }
                        } label: { Text(verbatim: l(.sectionNew)) }
                    }
                    .fixedSize()
                }
                NewHostButton(window: window, presentation: presentation)
            }
        }
    }

    private var folderBadge: FolderBadge? {
        guard let folder = model.folder, let color = folderColor else { return nil }
        return FolderBadge(symbol: .system(folder.symbol), color: color, size: 30)
    }

    private var sortMenu: some View {
        ToolbarMenuButton(
            accessibilityLabel: l(.hostsSortAccessibility, sortName(model.sortOrder)),
            systemImage: "arrow.up.arrow.down"
        ) {
            Picker(selection: $model.sortOrder) {
                ForEach(HostSortOrder.allCases) { order in
                    Text(verbatim: sortName(order)).tag(order)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        }
        .fixedSize()
    }

    private func sortName(_ order: HostSortOrder) -> String {
        switch order {
        case .manual: l(.sortManual)
        case .name: l(.sortName)
        case .address: l(.sortAddress)
        case .lastConnected: l(.sortLastConnected)
        }
    }

    private var emptyFolder: some View {
        ServiceEmptyCard(
            systemImage: model.folder == nil ? "server.rack" : "tray",
            title: model.folder == nil ? l(.hostsEmptyTitle) : l(.folderEmptyTitle),
            message: model.folder == nil ? l(.hostsEmptyMessage) : l(.folderEmptyMessage)
        ) {
            Button { window.newHost() } label: { Text(verbatim: l(.toolbarNewHost)) }
                .buttonStyle(.prismPrimary)
        }
    }
}

private struct CompactHostSearch: View {
    @Binding var text: String
    var focusRequest: Int
    @State private var isPresented = false
    @FocusState private var isFocused: Bool
    @Environment(\.localizer) private var l

    var body: some View {
        PrismIconButton(systemImage: "magnifyingglass", accessibilityLabel: l(.hostsSearchShortPrompt), isActive: !text.isEmpty) {
            isPresented = true
        }
        .help(Text(verbatim: l(.hostsSearchPrompt)))
        .onChange(of: focusRequest) { _, _ in
            isPresented = true
            isFocused = true
        }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            PrismSearchField(text: $text, prompt: l(.hostsSearchShortPrompt), clearLabel: l(.commonClear), focus: $isFocused)
                .frame(width: 240)
                .padding(12)
                .defaultFocus($isFocused, true)
        }
    }
}
