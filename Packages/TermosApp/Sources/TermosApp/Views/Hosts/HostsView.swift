import SwiftUI
import TermosDesign
import TermosStore

/// The hosts of one folder, or all hosts: search, sort, grid or list, reorder by dragging.
struct HostsView: View {
    @Bindable var window: WindowModel
    @State private var model: HostsViewModel
    @FocusState private var searchFocused: Bool
    @Environment(\.localizer) private var l

    init(window: WindowModel, folder: UUID?) {
        self.window = window
        _model = State(initialValue: HostsViewModel(folder: folder, environment: window.environment))
    }

    private var environment: AppEnvironment { window.environment }

    var body: some View {
        let hosts = model.visibleHosts
        let scope = model.canReorder ? hosts.map(\.id) : nil
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header.padding(.bottom, 20)
                StorageWarningBanner().padding(.bottom, 16)
                if model.members.isEmpty {
                    emptyFolder
                } else if hosts.isEmpty {
                    ServiceEmptyCard(systemImage: "magnifyingglass", title: l(.hostsNoMatchTitle), message: l(.hostsNoMatchMessage, model.searchText)) {
                        EmptyView()
                    }
                } else {
                    TimelineView(.everyMinute) { context in
                        if environment.settings.homeLayout == .grid {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 16)], spacing: 16) {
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
                }
            }
            .pageInsets()
        }
        .background(WindowBackdrop(colors: folderColor.map { [$0] } ?? [.violet, .teal], intensity: 0.8))
        .onChange(of: window.searchFocusRequest) { _, _ in searchFocused = true }
    }

    private var folderColor: HostColor? {
        model.folder.map { Presentation.folderColor($0) }
    }

    private var header: some View {
        ScreenHeader(
            overline: l(.hostsCount, model.members.count),
            title: model.folder?.name ?? l(.sidebarAllHosts),
            folderBadge: folderBadge
        ) {
            HStack(spacing: 8) {
                PrismSearchField(text: $model.searchText, prompt: l(.hostsSearchPrompt), clearLabel: l(.commonClear), focus: $searchFocused)
                    .frame(minWidth: 100, idealWidth: 170, maxWidth: 240)
                sortMenu
                LayoutPicker(layout: Bindable(environment.settings).homeLayout)
                    .fixedSize()
                if let folder = model.folder {
                    PrismIconButton(systemImage: "pencil", accessibilityLabel: l(.folderEdit)) {
                        window.editFolder(folder.id)
                    }
                }
                NewHostButton(window: window)
            }
        }
    }

    private var folderBadge: FolderBadge? {
        guard let folder = model.folder, let color = folderColor else { return nil }
        return FolderBadge(symbol: .system(folder.symbol), color: color, size: 30)
    }

    private var sortMenu: some View {
        Menu {
            Picker(selection: $model.sortOrder) {
                ForEach(HostSortOrder.allCases) { order in
                    Text(verbatim: sortName(order)).tag(order)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .menuStyle(.button)
        .fixedSize()
        .help(Text(verbatim: l(.hostsSortLabel, sortName(model.sortOrder))))
        .accessibilityLabel(Text(verbatim: l(.hostsSortAccessibility, sortName(model.sortOrder))))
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
