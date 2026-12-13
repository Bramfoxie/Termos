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
                StorageWarningBanner().padding(.bottom, 16)
                header
                controls.padding(.top, 20).padding(.bottom, 16)
                if model.members.isEmpty {
                    emptyFolder
                } else if hosts.isEmpty {
                    GlassCard(padding: 14) {
                        PanelEmptyState(systemImage: "magnifyingglass", title: l(.hostsNoMatchTitle), message: l(.hostsNoMatchMessage, model.searchText))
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
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(WindowBackdrop(colors: folderColor.map { [$0] } ?? [.violet, .teal], intensity: 0.8))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                LayoutPicker(layout: Bindable(environment.settings).homeLayout)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { window.newHost() } label: {
                    Label { Text(verbatim: l(.toolbarNewHost)) } icon: { Image(systemName: "plus") }
                        .labelStyle(.titleAndIcon)
                }
                .help(Text(verbatim: l(.toolbarNewHostHelp)))
            }
        }
        .onChange(of: window.searchFocusRequest) { _, _ in searchFocused = true }
    }

    private var folderColor: HostColor? {
        model.folder.map { Presentation.folderColor($0, decorations: environment.decorations) }
    }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 14) {
            if let folder = model.folder, let color = folderColor {
                FolderBadge(symbol: .system(folder.symbol), color: color, size: 44)
            }
            ScreenHeader(overline: l(.hostsCount, model.members.count), title: model.folder?.name ?? l(.sidebarAllHosts))
            if let folder = model.folder {
                Button { window.editFolder(folder.id) } label: {
                    Label { Text(verbatim: l(.folderEdit)) } icon: { Image(systemName: "pencil") }
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .padding(.bottom, 6)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            PrismSearchField(text: $model.searchText, prompt: l(.hostsSearchPrompt), clearLabel: l(.commonClear), focus: $searchFocused)
                .frame(maxWidth: 320)
            Spacer()
            Menu {
                Picker(selection: $model.sortOrder) {
                    ForEach(HostSortOrder.allCases) { order in
                        Text(verbatim: sortName(order)).tag(order)
                    }
                } label: { EmptyView() }
                .pickerStyle(.inline)
            } label: {
                Label { Text(verbatim: l(.hostsSortLabel, sortName(model.sortOrder))) } icon: { Image(systemName: "arrow.up.arrow.down") }
            }
            .menuStyle(.button)
            .buttonStyle(.prism(.secondary, size: .small))
            .fixedSize()
            .accessibilityLabel(Text(verbatim: l(.hostsSortAccessibility, sortName(model.sortOrder))))
        }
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
        GlassCard(padding: 24) {
            VStack(spacing: 14) {
                Image(systemName: model.folder == nil ? "server.rack" : "tray")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .accessibilityHidden(true)
                Text(verbatim: model.folder == nil ? l(.hostsEmptyTitle) : l(.folderEmptyTitle))
                    .prismText(.sectionHead)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Text(verbatim: model.folder == nil ? l(.hostsEmptyMessage) : l(.folderEmptyMessage))
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .multilineTextAlignment(.center)
                Button { window.newHost() } label: { Text(verbatim: l(.toolbarNewHost)) }
                    .buttonStyle(.prismPrimary)
            }
            .frame(maxWidth: .infinity)
        }
    }
}
