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
        ScreenScaffold {
            topBar
        } content: {
            ScrollView {
                content(hosts: hosts, scope: scope)
            }
        }
        .background(WindowBackdrop(colors: folderColor.map { [$0] } ?? [.violet, .teal], intensity: 0.8))
    }

    private func content(hosts: [HostSnapshot], scope: [UUID]?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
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
        .screenContentInsets()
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

    /// Search at the leading end; sort, layout, the folder menu and New host at the trailing end.
    private var topBar: some View {
        TopBar { presentation in
            if presentation == .expanded {
                PrismSearchField(
                    text: $model.searchText, prompt: l(.hostsSearchShortPrompt), clearLabel: l(.commonClear),
                    focus: $searchFocused, size: PrismWindowLayout.barControl
                )
                .frame(minWidth: 180, idealWidth: 260, maxWidth: 300)
                .help(Text(verbatim: l(.hostsSearchPrompt)))
                .onChange(of: window.searchFocusRequest) { _, _ in searchFocused = true }
            } else {
                CompactHostSearch(text: $model.searchText, focusRequest: window.searchFocusRequest)
            }
        } trailing: { presentation in
            HStack(spacing: PrismSpacing.s8) {
                sortMenu
                LayoutPicker(layout: Bindable(environment.settings).homeLayout, size: PrismWindowLayout.barControl)
                    .fixedSize()
                if let folder = model.folder {
                    ToolbarMenuButton(accessibilityLabel: l(.folderActions, folder.name), systemImage: "ellipsis", size: PrismWindowLayout.barControl) {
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

    private var sortMenu: some View {
        ToolbarMenuButton(
            accessibilityLabel: l(.hostsSortAccessibility, sortName(model.sortOrder)),
            systemImage: "arrow.up.arrow.down", size: PrismWindowLayout.barControl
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
        TopBarIconButton(systemImage: "magnifyingglass", title: l(.hostsSearchShortPrompt), isActive: !text.isEmpty) {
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
