import SwiftUI
import TermosDesign

struct HomeScreen: View {
    var body: some View {
        MockFrame {
            HomeWindowContent(selectedSidebarItem: "home")
        }
    }
}

/// The home window without the frame, shared with the editor screen behind its sheet.
struct HomeWindowContent: View {
    var selectedSidebarItem: String

    @State private var query = ""
    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        ZStack(alignment: .topLeading) {
            AmbientWash(colors: [.coral, .violet, .teal])
            HStack(alignment: .top, spacing: 24) {
                mainColumn
                sideColumn
                    .frame(width: 316)
            }
            .padding(.leading, 264)
            .padding(.trailing, 24)
            .padding(.top, 58)
            HStack(spacing: 8) {
                ToolbarGroup {
                    PrismIconButton(systemImage: "square.grid.2x2", accessibilityLabel: "Grid", isActive: true, style: .toolbar, action: {})
                    PrismIconButton(systemImage: "list.bullet", accessibilityLabel: "List", style: .toolbar, action: {})
                }
                ToolbarGroup {
                    ToolbarTextButton("New host", systemImage: "plus", action: {})
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.top, 10)
            .padding(.trailing, 16)
            HomeSidebar(selection: selectedSidebarItem)
                .frame(width: 240)
                .padding(8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var mainColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: "Saturday, 12 December")
                .prismText(.overline)
                .foregroundStyle(PrismColorToken.inkTertiary)
            Text(verbatim: "Where to next?")
                .prismText(.title)
                .padding(.top, 6)
            QuickConnectField(
                text: $query,
                prompt: Text(AttributedString("Connect to a host, or type ") + monoPrompt),
                accessibilityLabel: "Connect to a host",
                onSubmit: {}
            )
            .padding(.top, 18)

            SectionHeader("Live sessions", actionTitle: "Show all", action: {})
                .padding(.top, 28)
                .padding(.bottom, 12)
            HStack(spacing: 16) {
                LiveSessionCard(host: Sample.apiEU, subtitle: "htop \u{00B7} 2h 14m", status: .connected, statusText: "Live", thumbnail: FakeThumbnail.image(FakeTerminal.htopMini, appearance: appearance), action: {})
                LiveSessionCard(host: Sample.dbPrimary, subtitle: "psql \u{00B7} 46m", status: .connected, statusText: "Live", thumbnail: FakeThumbnail.image(FakeTerminal.psqlMini, appearance: appearance), action: {})
                LiveSessionCard(host: Sample.stagingWeb, subtitle: "Retrying in 3 s", status: .connecting, statusText: "Reconnecting", thumbnail: FakeThumbnail.image(FakeTerminal.buildMini, appearance: appearance), action: {})
            }

            SectionHeader("Pinned", actionTitle: "Edit", action: {})
                .padding(.top, 28)
                .padding(.bottom, 12)
            HStack(spacing: 16) {
                PinnedHostCard(host: Sample.apiEU, status: .connected, pinLabel: "Pinned", action: {})
                PinnedHostCard(host: Sample.edgeProxy, status: .idle, lastSeen: "1 h ago", pinLabel: "Pinned", action: {})
                PinnedHostCard(host: Sample.buildMac, status: .idle, lastSeen: "Yesterday", pinLabel: "Pinned", action: {})
                PinnedHostCard(host: Sample.nas, status: .failed, statusText: "Unreachable", pinLabel: "Pinned", action: {})
            }

            SectionHeader("Recent", actionTitle: "All hosts", action: {})
                .padding(.top, 28)
                .padding(.bottom, 12)
            GlassList {
                HostListRow(host: Sample.ciRunner, status: .idle, statusText: "Idle", lastSeen: "3 h ago", action: {})
                HostListRow(host: Sample.grafana, status: .idle, statusText: "Idle", lastSeen: "Yesterday", action: {})
                HostListRow(host: Sample.acmeShop, status: .idle, statusText: "Idle", lastSeen: "Tuesday", action: {})
                HostListRow(host: Sample.k8sNode, status: .idle, statusText: "Idle", lastSeen: "8 Dec", action: {})
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var monoPrompt: AttributedString {
        var text = AttributedString("user@address")
        text.font = .system(size: 14, weight: .medium, design: .monospaced)
        text.foregroundColor = PrismColorToken.inkSecondary.color(in: appearance)
        return text
    }

    private var sideColumn: some View {
        VStack(spacing: 16) {
            GlassCard {
                VStack(spacing: 0) {
                    PanelHeader("Forwards", systemImage: "arrow.left.arrow.right", note: "4 active")
                        .padding(.bottom, 8)
                    PanelRows {
                        SummaryRow("Postgres prod", detail: ":15432 -> db-primary:5432", systemImage: "arrow.right", color: .teal) { StatusLabel("Active", status: .connected, size: .small) }
                        SummaryRow("Grafana", detail: ":3000 -> grafana:3000", systemImage: "arrow.right", color: .orange) { StatusLabel("Active", status: .connected, size: .small) }
                        SummaryRow("Webhook relay", detail: "api-eu-1:8080 -> :4000", systemImage: "arrow.left", color: .coral) { StatusLabel("Listening", status: .idle, size: .small) }
                        SummaryRow("SOCKS via edge", detail: ":1080 dynamic", systemImage: "globe", color: .amber) { StatusLabel("Active", status: .connected, size: .small) }
                        SummaryRow("Kibana", detail: ":5601 port in use", systemImage: "arrow.right", color: .pink) { StatusLabel("Failed", status: .failed, size: .small) }
                    }
                }
            }
            GlassCard {
                VStack(alignment: .leading, spacing: 14) {
                    PanelHeader("Transfers", systemImage: "arrow.up.arrow.down", note: "1 running")
                    TransferRow(fileName: "termos-api-2.4.1.tar.gz", direction: .upload, color: .coral, progress: 0.62, state: .running, detail: "to api-eu-1 \u{00B7} 12.4 MB/s \u{00B7} 15 s left", trailingNote: "62%", style: .compact, fileSystemImage: "archivebox")
                    TransferRow(fileName: "pg_dump-2026-12-12.sql.gz", direction: .download, color: .teal, progress: 0.38, state: .paused, detail: "from db-primary \u{00B7} 271 of 712 MB", trailingNote: "Paused", style: .compact, fileSystemImage: "cylinder.split.1x2")
                }
            }
            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    PanelHeader("AI access", systemImage: "sparkles", note: "1 agent")
                    HStack(spacing: 10) {
                        HostTile(symbol: .globe, color: .amber, size: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: "Claude Code on edge-proxy")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text(verbatim: "Waiting for your approval")
                                .font(.system(size: 11.5))
                                .foregroundStyle(PrismColorToken.inkTertiary)
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button {} label: { Text(verbatim: "Review") }
                            .buttonStyle(.prism(.secondary, size: .small))
                    }
                }
            }
        }
        .padding(.top, 77)
    }
}

/// Rows separated by hairlines, without a background.
struct PanelRows<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { subviews in
                ForEach(Array(subviews.enumerated()), id: \.element.id) { index, subview in
                    if index > 0 {
                        Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
                    }
                    subview
                }
            }
        }
    }
}

struct HomeSidebar: View {
    var selection: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SidebarRow("Home", icon: .symbol("square.grid.2x2"), isSelected: selection == "home", action: {})
            SidebarRow("Sessions", icon: .symbol("terminal"), trailing: .live("3"), action: {})
            SidebarRow("Forwards", icon: .symbol("arrow.left.arrow.right"), trailing: .count("4 active"), action: {})
            SidebarRow("Transfers", icon: .symbol("arrow.up.arrow.down"), trailing: .count("1"), action: {})
            SidebarRow("AI access", icon: .symbol("sparkles"), action: {})
            SidebarSectionHeader("Folders")
            SidebarRow("Production", icon: .folder(.rack, .coral), trailing: .count("6"), isSelected: selection == "prod", action: {})
            SidebarRow("Staging", icon: .folder(.flask, .violet), trailing: .count("3"), action: {})
            SidebarRow("Databases", icon: .folder(.database, .teal), trailing: .count("4"), action: {})
            SidebarRow("Homelab", icon: .folder(.house, .green), trailing: .count("5"), action: {})
            SidebarRow("Clients", icon: .folder(.briefcase, .amber), trailing: .count("2"), action: {})
            Spacer(minLength: 0)
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            HStack(spacing: 10) {
                BrandMark(size: 28)
                Text(verbatim: "Termos")
                    .font(.system(size: 14, weight: .bold))
                    .tracking(-0.14)
                Spacer()
                PrismIconButton(systemImage: "gearshape", accessibilityLabel: "Settings", style: .toolbar, diameter: 26, action: {})
            }
            .padding(.horizontal, 8)
            .padding(.top, 10)
            .padding(.bottom, 4)
        }
        .padding(EdgeInsets(top: 52, leading: 10, bottom: 10, trailing: 10))
        .frame(maxHeight: .infinity, alignment: .top)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous))
        .overlay(alignment: .topLeading) {
            TrafficLights().padding(.leading, 20 - 8).padding(.top, 20 - 8)
        }
        .overlay(alignment: .topTrailing) {
            Image(systemName: "sidebar.left")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(PrismColorToken.inkTertiary)
                .padding(.trailing, 14)
                .padding(.top, 16)
        }
    }
}
