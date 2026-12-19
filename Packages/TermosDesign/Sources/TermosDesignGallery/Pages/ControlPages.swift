import SwiftUI
import TermosDesign

struct ButtonsPage: View {
    var body: some View {
        CatalogPage(title: "Buttons") {
            CatalogSection(title: "Text buttons", note: "Selected does not apply to push buttons and is left out.") {
                VStack(alignment: .leading, spacing: 28) {
                    ForEach(PrismButtonStyle.Kind.allCases, id: \.self) { kind in
                        StatesRow(title: kind.rawValue, states: [.normal, .hover, .pressed, .focused, .disabled], spacing: 28) { _ in
                            Button {} label: {
                                Label { Text(verbatim: title(kind)) } icon: { Image(systemName: icon(kind)) }
                            }
                            .buttonStyle(.prism(kind))
                        }
                    }
                }
            }
            CatalogSection(title: "Sizes") {
                HStack(spacing: 16) {
                    ForEach([PrismControlSize.small, .regular, .large], id: \.self) { size in
                        Button {} label: { Text(verbatim: "Connect") }.buttonStyle(.prism(.primary, size: size))
                        Button {} label: { Text(verbatim: "Cancel") }.buttonStyle(.prism(.secondary, size: size))
                    }
                }
                Button {} label: { Text(verbatim: "Full width") }
                    .buttonStyle(.prism(.primary, size: .large, fullWidth: true))
                    .frame(width: 360)
            }
            CatalogSection(title: "Icon buttons") {
                StatesRow(title: "Standalone", spacing: 34) { state in
                    PrismIconButton(systemImage: "plus", accessibilityLabel: "New tab", isActive: state.isSelected) {}
                }
                StatesRow(title: "toolbar", spacing: 34) { state in
                    ToolbarGroup {
                        PrismIconButton(systemImage: "sidebar.left", accessibilityLabel: "Sidebar", isActive: state.isSelected, style: .toolbar) {}
                    }
                }
                HStack(spacing: 18) {
                    ToolbarGroup {
                        PrismIconButton(systemImage: "arrow.up.arrow.down", accessibilityLabel: "Transfers", style: .toolbar) {}
                        PrismIconButton(systemImage: "point.3.connected.trianglepath.dotted", accessibilityLabel: "Forwards", style: .toolbar) {}
                        PrismIconButton(systemImage: "sparkles", accessibilityLabel: "AI access", isActive: true, style: .toolbar) {}
                    }
                    ToolbarGroup {
                        ToolbarTextButton("New host", systemImage: "plus") {}
                    }
                    ToolbarGroup {
                        ToolbarTextButton("New forward", systemImage: "plus") {}
                        ToolbarMenuButton(accessibilityLabel: "More") { Button("New folder") {} }
                    }
                    KeyHint("\u{2318}")
                    KeyHint("K")
                    Button {} label: { HStack(spacing: 6) { Text(verbatim: "Save"); KeyHint("\u{21A9}", onAccent: true) } }
                        .buttonStyle(.prismPrimary)
                }
            }
        }
    }

    private func title(_ kind: PrismButtonStyle.Kind) -> String {
        switch kind {
        case .primary: "Connect"
        case .secondary: "Cancel"
        case .destructive: "Delete host"
        case .destructiveProminent: "Replace key"
        case .link: "Show details"
        }
    }

    private func icon(_ kind: PrismButtonStyle.Kind) -> String {
        switch kind {
        case .primary: "bolt.fill"
        case .secondary: "xmark"
        case .destructive, .destructiveProminent: "trash"
        case .link: "chevron.right"
        }
    }
}

struct NavigationPage: View {
    @State private var segment = "general"
    @State private var view = "grid"
    @State private var selectedTab: String? = "api-eu-1"

    var body: some View {
        CatalogPage(title: "Navigation") {
            CatalogSection(title: "Tab capsule", note: "Host tint on the active tab. Spinner while connecting, agent badge while AI access drives the session.") {
                StatesRow(title: "active", states: [.normal, .hover, .pressed, .focused, .disabled], spacing: 14) { _ in
                    TabCapsule(item: Sample.tabs()[0], isActive: true, closeLabel: "Close tab", onSelect: {}, onClose: {})
                }
                StatesRow(title: "inactive", states: [.normal, .hover, .pressed, .focused, .disabled], spacing: 14) { _ in
                    TabCapsule(item: Sample.tabs()[1], isActive: false, closeLabel: "Close tab", onSelect: {}, onClose: {})
                }
                HStack(spacing: 14) {
                    ForEach(Sample.tabs(agent: true).suffix(2)) { tab in
                        TabCapsule(item: tab, isActive: false, closeLabel: "Close tab", agentLabel: "Agent is driving", onSelect: {}, onClose: {})
                    }
                    TabCapsule(item: Sample.tabs()[0], isActive: false, compact: true, closeLabel: "Close tab", onSelect: {})
                }
            }
            CatalogSection(title: "Tab strip", note: "Scrolls when full; the overflow menu lists every tab. Tabs reorder by drag. In the top bar of the main window the strip has no home button.") {
                VStack(alignment: .leading, spacing: 14) {
                    TabStrip(tabs: Sample.tabs(), selection: $selectedTab, labels: Sample.tabLabels, onNewTab: {}, onClose: { _ in }, onMove: { _, _ in })
                        .frame(width: 1000)
                    TabStrip(tabs: Sample.tabs(), selection: $selectedTab, labels: Sample.tabLabels, onHome: {}, onNewTab: {}, onClose: { _ in }, onMove: { _, _ in })
                        .frame(width: 1000)
                    TabStrip(tabs: Sample.tabs(agent: true) + Sample.tabs().map { tab in
                        var copy = tab
                        copy.id = tab.id + "-2"
                        return copy
                    }, selection: $selectedTab, labels: Sample.tabLabels, onHome: {}, onNewTab: {}, onClose: { _ in }, onMove: { _, _ in })
                        .frame(width: 640)
                }
                .padding(12)
                .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous))
            }
            CatalogSection(title: "List rows", note: "The highlight keeps the same gap to the list edge and the separators, with corners concentric with the list.") {
                Grid(alignment: .topLeading, horizontalSpacing: 24, verticalSpacing: 28) {
                    ForEach([DemoState.hover, .pressed, .focused]) { state in
                        GridRow {
                            listRowDemo("\(listRowPositionName(state)) row, \(state.title.lowercased())") {
                                GlassList {
                                    ForEach(Array([Sample.ciRunner, Sample.grafana, Sample.acmeShop].enumerated()), id: \.offset) { index, host in
                                        HostListRow(host: host, status: .idle, lastSeen: "3 h ago", action: {})
                                            .prismForcedInteraction(index == listRowPosition(state) ? state.forced : nil)
                                    }
                                }
                            }
                            listRowDemo("Only row, \(state.title.lowercased())") {
                                GlassList {
                                    HostListRow(host: Sample.k8sNode, status: .idle, lastSeen: "8 Dec", action: {})
                                        .prismForcedInteraction(state.forced)
                                }
                            }
                        }
                    }
                }
            }
            HStack(alignment: .top, spacing: 40) {
                CatalogSection(title: "Sidebar rows") {
                    VStack(alignment: .leading, spacing: 18) {
                        StatesRow(title: "symbol", states: [.normal, .hover, .pressed], spacing: 10) { state in
                            SidebarRow("Recent", icon: .symbol("clock"), trailing: .count("12"), isSelected: state.isSelected) {}.frame(width: 190)
                        }
                        StatesRow(title: "", states: [.focused, .selected, .disabled], spacing: 10) { state in
                            SidebarRow("Production", icon: .folder(.rack, .coral), trailing: .count("4"), isSelected: state.isSelected) {}.frame(width: 190)
                        }
                        StatesRow(title: "host", states: [.normal, .selected], spacing: 10) { state in
                            SidebarRow("api-eu-1", icon: .host(.bolt, .coral), trailing: .live("Live"), isSelected: state.isSelected) {}.frame(width: 190)
                        }
                        StatesRow(title: "rail", states: [.normal, .hover, .pressed, .focused, .selected], spacing: 10) { state in
                            SidebarRailButton("Sessions", icon: .symbol("apple.terminal"), badge: .live("2"), isSelected: state.isSelected) {}
                        }
                        StatesRow(title: "", states: [.normal, .selected, .disabled], spacing: 10) { state in
                            SidebarRailButton("Production", icon: .folder(.rack, .coral), badge: .attention("3"), isSelected: state.isSelected) {}
                        }
                    }
                }
                CatalogSection(title: "Headers") {
                    VStack(alignment: .leading, spacing: 16) {
                        SidebarSectionHeader("Folders")
                        SectionHeader("Recent", actionTitle: "Show all") {}
                        SectionHeader("Pinned")
                        GroupLabel("Connection")
                        PanelHeader("Forwards", systemImage: "point.3.connected.trianglepath.dotted", note: "3 active")
                    }
                    .frame(width: 320)
                }
            }
            CatalogSection(title: "Segmented control") {
                StatesRow(title: "field", states: [.normal, .hover, .focused, .disabled], spacing: 24) { _ in
                    PrismSegmentedControl(selection: $segment, segments: [
                        PrismSegment("general", title: "General"),
                        PrismSegment("auth", title: "Auth"),
                        PrismSegment("forwards", title: "Forwards"),
                    ])
                }
                StatesRow(title: "glass, icons", states: [.normal, .hover, .focused, .disabled], spacing: 24) { _ in
                    PrismSegmentedControl(selection: $view, segments: [
                        PrismSegment("grid", systemImage: "square.grid.2x2", accessibilityLabel: "Grid"),
                        PrismSegment("list", systemImage: "list.bullet", accessibilityLabel: "List"),
                    ], style: .glass)
                }
            }
            CatalogSection(title: "Menu rows", note: "Selected is the keyboard highlight.") {
                HStack(alignment: .top, spacing: 30) {
                    VStack(spacing: 2) {
                        MenuRow("Connect", systemImage: "bolt", shortcut: "\u{21A9}") {}
                        MenuRow("Duplicate", systemImage: "plus.square.on.square", shortcut: "\u{2318}D") {}
                            .prismForcedInteraction(.hover)
                        MenuRow("Pinned", systemImage: "pin", isChecked: true) {}
                        MenuRow("Open in new window", systemImage: "macwindow") {}.disabled(true)
                        MenuRow("Delete", systemImage: "trash", shortcut: "\u{232B}", isDestructive: true) {}
                    }
                    .padding(6)
                    .frame(width: 280)
                    .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.popover, style: .continuous), level: .sheet, shadow: .float)
                }
            }
        }
    }
}

private func listRowDemo(_ title: String, @ViewBuilder content: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 10) {
        Text(verbatim: title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(PrismColorToken.inkSecondary)
        content()
            .frame(width: 520)
    }
}

/// The row of a three-row list that shows the state: first for hover, middle for pressed, last for focus.
private func listRowPosition(_ state: DemoState) -> Int {
    switch state {
    case .hover: 0
    case .pressed: 1
    default: 2
    }
}

private func listRowPositionName(_ state: DemoState) -> String {
    ["First", "Middle", "Last"][listRowPosition(state)]
}
